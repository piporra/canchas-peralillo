-- Cancha 3 = "Cancha Tío César": solo para partidos sin reserva (no se reserva por la app).
alter table public.partidos drop constraint if exists partidos_cancha_check;
alter table public.partidos add constraint partidos_cancha_check check (cancha = any (array[1, 2, 3]));
-- crear_partido acepta p_cancha in (1, 2, 3) (migración club_tenis_27_cancha_tio_cesar).
