-- ============================================================
-- Миграция 11: Аудит отмены бронирования
--
-- Цели:
--   1. Фиксировать, КТО и КОГДА отменил бронь:
--      • колонки bookings.cancelled_at / bookings.cancelled_by;
--      • журнал booking_audit (кто, что, когда).
--   2. Разрешить админам отменять любые брони (раньше мог только владелец).
--
-- Примечания:
--   • Функция cancel_booking основана на версии из миграции 3 (возврат минут)
--     и дополнена аудитом + правом админа.
--   • Если после миграции 9/10 функция create_booking переопределялась,
--     её логика не затрагивается — аудит создания см. в конце файла
--     (триггер + опциональная правка create_booking).
-- ============================================================

-- ------------------------------------------------------------
-- Шаг 1: Колонки аудита в bookings
-- ------------------------------------------------------------
ALTER TABLE public.bookings
  ADD COLUMN IF NOT EXISTS cancelled_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS cancelled_by UUID REFERENCES public.subscribers(id);

-- ------------------------------------------------------------
-- Шаг 2: Таблица журнала
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.booking_audit (
  id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  booking_id UUID NOT NULL,
  action TEXT NOT NULL CHECK (action IN ('created', 'cancelled')),
  actor_sub_id UUID REFERENCES public.subscribers(id),
  actor_chat_id BIGINT,
  actor_is_admin BOOLEAN NOT NULL DEFAULT FALSE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_booking_audit_booking
  ON public.booking_audit(booking_id);
CREATE INDEX IF NOT EXISTS idx_booking_audit_actor
  ON public.booking_audit(actor_sub_id, created_at);

ALTER TABLE public.booking_audit ENABLE ROW LEVEL SECURITY;

-- Политики RLS не создаются: чтение журнала — через SQL-редактор Supabase
-- или админскую RPC-функцию; запись — только из SECURITY DEFINER функций
-- (владелец таблицы, RLS их не ограничивает). Напрямую клиентам писать
-- и читать журнал запрещено.

-- ------------------------------------------------------------
-- Шаг 3: cancel_booking — аудит + право админа
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.cancel_booking(p_init_data TEXT, p_booking_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, extensions
AS $$
DECLARE
  v_user JSONB;
  v_sub_id UUID;
  v_actor_chat BIGINT;
  v_is_admin BOOLEAN;
  v_row bookings;
  v_refund INTEGER;
  v_balance_after INTEGER;
BEGIN
  v_user := private.tg_verify_init_data(p_init_data);

  SELECT s.id, s.chat_id, s.is_admin
    INTO v_sub_id, v_actor_chat, v_is_admin
    FROM subscribers s
   WHERE s.chat_id = (v_user->>'id')::BIGINT AND s.is_active;
  IF v_sub_id IS NULL THEN
    RAISE EXCEPTION 'AUTH_INVALID';
  END IF;

  UPDATE bookings
     SET status = 'cancelled',
         cancelled_at = NOW(),
         cancelled_by = v_sub_id
   WHERE id = p_booking_id
     AND status = 'active'
     AND (user_id = v_sub_id OR coalesce(v_is_admin, FALSE))
  RETURNING * INTO v_row;

  IF v_row.id IS NULL THEN
    RAISE EXCEPTION 'BOOKING_NOT_FOUND';
  END IF;

  -- Аудит: кто и когда отменил
  INSERT INTO booking_audit (booking_id, action, actor_sub_id, actor_chat_id, actor_is_admin)
  VALUES (p_booking_id, 'cancelled', v_sub_id, v_actor_chat, coalesce(v_is_admin, FALSE));

  -- Возврат минут (как в миграции 3)
  SELECT COALESCE(-SUM(t.minutes_delta), 0) INTO v_refund
    FROM balance_transactions t
   WHERE t.booking_id = p_booking_id;

  IF v_refund > 0 THEN
    v_balance_after := private.apply_balance_change(
      v_sub_id, v_row.room_id, v_refund, 'refund', p_booking_id, NULL
    );
  END IF;

  RETURN to_jsonb(v_row) || jsonb_build_object(
    'refund_minutes', GREATEST(v_refund, 0),
    'balance_after', v_balance_after
  );
END;
$$;

REVOKE ALL ON FUNCTION public.cancel_booking(TEXT, UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.cancel_booking(TEXT, UUID) TO anon, authenticated;

-- ------------------------------------------------------------
-- Шаг 4: Аудит создания брони (триггер)
--
-- Триггер пишет журнал при INSERT в bookings. Кем создана бронь —
-- видно по user_id (или on_behalf — создаётся админом, но user_id
-- указывает на «от имени кого»). Точность «кто именно нажал кнопку»
-- при создании есть только внутри create_booking: туда можно
-- добавить такой же INSERT в booking_audit с actor = сам создатель.
-- Триггер ниже — универсальный минимум без правки create_booking.
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_audit_booking_created()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, extensions
AS $$
BEGIN
  INSERT INTO booking_audit (booking_id, action, actor_sub_id, actor_is_admin)
  VALUES (NEW.id, 'created', NEW.user_id, FALSE);
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_audit_booking_created ON public.bookings;
CREATE TRIGGER trg_audit_booking_created
  AFTER INSERT ON public.bookings
  FOR EACH ROW
  EXECUTE FUNCTION public.fn_audit_booking_created();

-- ------------------------------------------------------------
-- Шаг 5 (опционально): разовый аудит уже отменённых броней
-- ------------------------------------------------------------
-- Заполнить cancelled_at для исторических отменённых броней по времени
-- refund-транзакции (кем — неизвестно, actor остаётся NULL):

-- UPDATE public.bookings b
--    SET cancelled_at = (
--          SELECT MAX(t.created_at) FROM public.balance_transactions t
--           WHERE t.booking_id = b.id AND t.type = 'refund'
--        )
--  WHERE b.status = 'cancelled' AND b.cancelled_at IS NULL;

-- ------------------------------------------------------------
-- Шаг 6: RPC для чтения журнала из приложения (нужен для клиента)
--
-- Две функции для админов:
--   • get_booking_audit        — журнал по конкретной брони;
--   • get_recent_cancellations — последние отмены (для секции
--     «История отмен» в кабинете админа).
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_booking_audit(
  p_init_data TEXT,
  p_booking_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, extensions
AS $$
DECLARE
  v_user JSONB;
  v_is_admin BOOLEAN;
BEGIN
  v_user := private.tg_verify_init_data(p_init_data);

  SELECT s.is_admin INTO v_is_admin
    FROM subscribers s
   WHERE s.chat_id = (v_user->>'id')::BIGINT AND s.is_active;

  IF NOT coalesce(v_is_admin, FALSE) THEN
    RAISE EXCEPTION 'ADMIN_ONLY';
  END IF;

  RETURN coalesce(
    (
      SELECT jsonb_agg(
               to_jsonb(a) || jsonb_build_object(
                 'actor_first_name', s.first_name,
                 'actor_last_name', s.last_name,
                 'actor_username', s.username
               ) ORDER BY a.created_at
             )
        FROM booking_audit a
        LEFT JOIN subscribers s ON s.id = a.actor_sub_id
       WHERE a.booking_id = p_booking_id
     ),
     '[]'::jsonb
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.get_recent_cancellations(
  p_init_data TEXT,
  p_limit INTEGER DEFAULT 30
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, extensions
AS $$
DECLARE
  v_user JSONB;
  v_is_admin BOOLEAN;
BEGIN
  v_user := private.tg_verify_init_data(p_init_data);

  SELECT s.is_admin INTO v_is_admin
    FROM subscribers s
   WHERE s.chat_id = (v_user->>'id')::BIGINT AND s.is_active;

  IF NOT coalesce(v_is_admin, FALSE) THEN
    RAISE EXCEPTION 'ADMIN_ONLY';
  END IF;

  RETURN coalesce(
    (
      SELECT jsonb_agg(
               jsonb_build_object(
                 'booking_id', b.id,
                 'room_name', b.room_name,
                 'date', b.date,
                 'start_time', b.start_time,
                 'end_time', b.end_time,
                 'title', b.title,
                 'user_name', b.user_name,
                 'cancelled_at', b.cancelled_at,
                 'actor_first_name', s.first_name,
                 'actor_last_name', s.last_name,
                 'actor_username', s.username,
                 'actor_is_admin', a.actor_is_admin
               ) ORDER BY b.cancelled_at DESC
             )
        FROM bookings b
        LEFT JOIN booking_audit a
               ON a.booking_id = b.id AND a.action = 'cancelled'
        LEFT JOIN subscribers s ON s.id = coalesce(a.actor_sub_id, b.cancelled_by)
       WHERE b.status = 'cancelled'
         AND b.cancelled_at IS NOT NULL
       LIMIT greatest(coalesce(p_limit, 30), 1)
     ),
     '[]'::jsonb
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_booking_audit(TEXT, UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_booking_audit(TEXT, UUID) TO anon, authenticated;
REVOKE ALL ON FUNCTION public.get_recent_cancellations(TEXT, INTEGER) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_recent_cancellations(TEXT, INTEGER) TO anon, authenticated;

-- ------------------------------------------------------------
-- Шаг 7: как проверить, кто отменил бронь
-- ------------------------------------------------------------
-- В SQL-редакторе Supabase (работает сразу после миграции):
--
-- SELECT a.created_at, a.action, a.actor_is_admin,
--        s.first_name, s.last_name, s.username, s.chat_id
--   FROM booking_audit a
--   LEFT JOIN subscribers s ON s.id = a.actor_sub_id
--  WHERE a.booking_id = '<id брони>'
--  ORDER BY a.created_at;
--
-- Исторические брони (до миграции) аудит не имеют — для них только
-- косвенные признаки (refund-транзакция, логи Supabase API).
-- ------------------------------------------------------------
