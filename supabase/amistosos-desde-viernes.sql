-- Amistosos de sábado/domingo: se reservan desde config.abreAmistosoDia (5 = viernes; 0 = sin regla).
-- Se aplica en reservar(...) y al cambiar una reserva de escalerilla a amistoso (editar_partido_reserva),
-- salvo para administradores (reservar_para y ediciones de admin no se restringen).
update public.config set datos = datos || '{"abreAmistosoDia": 5}'::jsonb where id = 1 and not (datos ? 'abreAmistosoDia');

create or replace function public.validar_amistoso(p_fecha date)
returns void language plpgsql stable security definer set search_path = public as $$
declare cfg jsonb; dow int := extract(isodow from p_fecha)::int; d int; v_ap date;
  hoy date := (now() at time zone 'America/Santiago')::date;
  dias text[] := array['lunes','martes','miércoles','jueves','viernes','sábado','domingo'];
begin
  if dow not in (6, 7) then return; end if;
  select datos into cfg from public.config where id = 1;
  d := coalesce((cfg ->> 'abreAmistosoDia')::int, 0);
  if d < 1 or d > 7 then return; end if;
  v_ap := p_fecha - (dow - d);
  if hoy < v_ap then
    raise exception 'Los partidos amistosos del % se reservan desde el % %. Antes de eso solo se reservan partidos de escalerilla.',
      to_char(p_fecha, 'DD/MM'), dias[d], to_char(v_ap, 'DD/MM');
  end if;
end $$;
revoke execute on function public.validar_amistoso(date) from public, anon, authenticated;
-- (reservar(6 parámetros) y editar_partido_reserva llaman a validar_amistoso cuando p_escalerilla = false;
--  ver migración club_tenis_26_amistosos_desde_viernes)
