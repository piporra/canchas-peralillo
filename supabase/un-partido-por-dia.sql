-- =====================================================================
-- Regla: cada jugador juega máximo 1 partido por día (config.limiteDiario),
-- sin importar quién agende. Cuenta las reservas confirmadas donde el
-- socio reservó o figura como rival, y los partidos sin reserva de ese día.
-- =====================================================================
create or replace function public.partidos_del_dia(p_socio uuid, p_fecha date, p_excluir text default null)
returns int language sql stable security definer set search_path = public as $$
  select (select count(*) from public.reservas r
           where r.estado = 'confirmada' and r.fecha = p_fecha
             and (r.user_id = p_socio or r.rival_id = p_socio)
             and (p_excluir is null or r.id <> p_excluir))::int
       + (select count(*) from public.partidos m
           where m.reserva_id is null and m.fecha = p_fecha
             and (m.jugador = p_socio or m.rival = p_socio))::int;
$$;
revoke execute on function public.partidos_del_dia(uuid, date, text) from public, anon, authenticated;

create or replace function public.validar_un_partido(p_socio uuid, p_fecha date, p_excluir text, p_es_yo boolean)
returns void language plpgsql stable security definer set search_path = public as $$
declare v_lim int; nom text;
begin
  if p_socio is null then return; end if;
  select coalesce((datos ->> 'limiteDiario')::int, 1) into v_lim from public.config where id = 1;
  if v_lim > 0 and public.partidos_del_dia(p_socio, p_fecha, p_excluir) >= v_lim then
    if p_es_yo then
      raise exception 'Ya tienes un partido ese día. Cada jugador puede jugar % por día.',
        case when v_lim = 1 then 'un partido' else v_lim || ' partidos' end;
    end if;
    select nombre into nom from public.perfiles where id = p_socio;
    raise exception '% ya tiene un partido ese día. Cada jugador puede jugar % por día.', coalesce(nom, 'Ese socio'),
      case when v_lim = 1 then 'un partido' else v_lim || ' partidos' end;
  end if;
end $$;
revoke execute on function public.validar_un_partido(uuid, date, text, boolean) from public, anon, authenticated;

-- Reserva propia (base)
CREATE OR REPLACE FUNCTION public.reservar(p_cancha integer, p_fecha date, p_hora integer)
 RETURNS reservas LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $function$
declare
  cfg      jsonb;
  hoy      date := (now() at time zone 'America/Santiago')::date;
  hora_ya  int  := extract(hour from (now() at time zone 'America/Santiago'))::int;
  dow      int  := extract(isodow from p_fecha)::int;
  esp      boolean;
  feriado  boolean;
  v_ap     date;
  v_fin    int;
  r        public.reservas;
begin
  if auth.uid() is null then
    raise exception 'Debes iniciar sesión para reservar.';
  end if;
  select datos into cfg from public.config where id = 1;
  perform 1 from public.perfiles where id = auth.uid();
  if not found then
    raise exception 'Completa tu perfil antes de reservar.';
  end if;
  if p_cancha not in (1, 2) then
    raise exception 'Esa cancha no existe.';
  end if;
  if p_fecha < hoy then
    raise exception 'Esa fecha ya pasó.';
  end if;
  if p_fecha = hoy and p_hora <= hora_ya then
    raise exception 'Ese horario ya pasó.';
  end if;
  esp := public.dia_especial(p_fecha, cfg);
  feriado := exists (select 1 from jsonb_array_elements(coalesce(cfg -> 'feriados', '[]'::jsonb)) f where f ->> 'fecha' = p_fecha::text);
  if coalesce((cfg ->> 'soloFinde')::boolean, false) and not esp then
    raise exception 'Por la app solo se reservan sábados, domingos y feriados.';
  end if;
  v_ap := least(
    case when dow in (6, 7) then p_fecha - (dow - coalesce((cfg ->> 'abreFindeDia')::int, 4)) end,
    case when feriado then p_fecha - coalesce((cfg ->> 'abreFeriadoDias')::int, 2) end
  );
  if v_ap is null then
    v_ap := p_fecha - (coalesce((cfg ->> 'diasAnticipacion')::int, 7) - 1);
  end if;
  if hoy < v_ap then
    raise exception 'Las reservas para el % se abren el %.', to_char(p_fecha, 'DD/MM'), to_char(v_ap, 'DD/MM');
  end if;
  select (b ->> 'fin')::int into v_fin
  from jsonb_array_elements(cfg -> (case when esp then 'jornadaFinde' else 'jornadaSemana' end)) b
  where (b ->> 'ini')::int = p_hora
  limit 1;
  if v_fin is null then
    raise exception 'Ese horario no está disponible ese día.';
  end if;
  perform public.validar_un_partido(auth.uid(), p_fecha, null, true);
  begin
    insert into public.reservas (user_id, cancha, fecha, hora, fin, socio, precio)
    values (auth.uid(), p_cancha, p_fecha, p_hora, v_fin, true, 0)
    returning * into r;
  exception when unique_violation then
    raise exception 'Ese horario se acaba de ocupar. Elige otro.';
  end;
  return r;
end;
$function$;

-- Reserva propia con tipo de partido y rival
CREATE OR REPLACE FUNCTION public.reservar(p_cancha integer, p_fecha date, p_hora integer, p_escalerilla boolean, p_rival uuid, p_rival_nombre text)
 RETURNS reservas LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $function$
declare r public.reservas; nom text := nullif(btrim(p_rival_nombre), '');
begin
  if p_escalerilla is null then
    raise exception 'Indica si es partido de la escalerilla.';
  end if;
  if p_rival is not null and (p_rival = auth.uid() or not exists (select 1 from public.perfiles where id = p_rival)) then
    raise exception 'Elige a otro socio como rival.';
  end if;
  if p_escalerilla and p_rival is null and nom is null then
    raise exception 'Para un partido de escalerilla indica con quién juegas.';
  end if;
  perform public.validar_un_partido(p_rival, p_fecha, null, false);
  r := public.reservar(p_cancha, p_fecha, p_hora);
  update public.reservas
     set escalerilla = p_escalerilla, rival_id = p_rival, rival_nombre = case when p_rival is null then nom end
   where id = r.id
  returning * into r;
  return r;
end;
$function$;

-- Reserva a nombre de otro socio (solo administradores)
CREATE OR REPLACE FUNCTION public.reservar_para(p_socio uuid, p_cancha integer, p_fecha date, p_hora integer, p_escalerilla boolean, p_rival uuid, p_rival_nombre text)
 RETURNS reservas
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  cfg      jsonb;
  hoy      date := (now() at time zone 'America/Santiago')::date;
  hora_ya  int  := extract(hour from (now() at time zone 'America/Santiago'))::int;
  dow      int  := extract(isodow from p_fecha)::int;
  esp      boolean;
  feriado  boolean;
  v_ap     date;
  v_fin    int;
  v_lim    int;
  n        int;
  nom      text := nullif(btrim(p_rival_nombre), '');
  r        public.reservas;
begin
  if not public.es_admin() then
    raise exception 'Solo el administrador puede reservar a nombre de otro socio.';
  end if;
  if p_socio is null or not exists (select 1 from public.perfiles where id = p_socio) then
    raise exception 'Elige al socio que reserva.';
  end if;
  if p_escalerilla is null then
    raise exception 'Indica si es partido de la escalerilla.';
  end if;
  if p_rival is not null and (p_rival = p_socio or not exists (select 1 from public.perfiles where id = p_rival)) then
    raise exception 'Elige a otro socio como rival.';
  end if;
  if p_escalerilla and p_rival is null and nom is null then
    raise exception 'Para un partido de escalerilla indica con quién juega.';
  end if;
  select datos into cfg from public.config where id = 1;
  if p_cancha not in (1, 2) then
    raise exception 'Esa cancha no existe.';
  end if;
  if p_fecha < hoy then
    raise exception 'Esa fecha ya pasó.';
  end if;
  if p_fecha = hoy and p_hora <= hora_ya then
    raise exception 'Ese horario ya pasó.';
  end if;
  esp := public.dia_especial(p_fecha, cfg);
  feriado := exists (select 1 from jsonb_array_elements(coalesce(cfg -> 'feriados', '[]'::jsonb)) f where f ->> 'fecha' = p_fecha::text);
  if coalesce((cfg ->> 'soloFinde')::boolean, false) and not esp then
    raise exception 'Por la app solo se reservan sábados, domingos y feriados.';
  end if;
  v_ap := least(
    case when dow in (6, 7) then p_fecha - (dow - coalesce((cfg ->> 'abreFindeDia')::int, 4)) end,
    case when feriado then p_fecha - coalesce((cfg ->> 'abreFeriadoDias')::int, 2) end
  );
  if v_ap is null then
    v_ap := p_fecha - (coalesce((cfg ->> 'diasAnticipacion')::int, 7) - 1);
  end if;
  if hoy < v_ap then
    raise exception 'Las reservas para el % se abren el %.', to_char(p_fecha, 'DD/MM'), to_char(v_ap, 'DD/MM');
  end if;
  select (b ->> 'fin')::int into v_fin
  from jsonb_array_elements(cfg -> (case when esp then 'jornadaFinde' else 'jornadaSemana' end)) b
  where (b ->> 'ini')::int = p_hora
  limit 1;
  if v_fin is null then
    raise exception 'Ese horario no está disponible ese día.';
  end if;
  perform public.validar_un_partido(p_socio, p_fecha, null, false);
  perform public.validar_un_partido(p_rival, p_fecha, null, false);
  begin
    insert into public.reservas (user_id, cancha, fecha, hora, fin, socio, precio, escalerilla, rival_id, rival_nombre)
    values (p_socio, p_cancha, p_fecha, p_hora, v_fin, true, 0, p_escalerilla, p_rival, case when p_rival is null then nom end)
    returning * into r;
  exception when unique_violation then
    raise exception 'Ese horario se acaba de ocupar. Elige otro.';
  end;
  return r;
end;
$function$;


-- Cambiar rival o tipo de partido de una reserva
CREATE OR REPLACE FUNCTION public.editar_partido_reserva(p_reserva text, p_escalerilla boolean, p_rival uuid, p_rival_nombre text)
 RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $function$
declare res public.reservas; nom text := nullif(btrim(p_rival_nombre), '');
begin
  select * into res from public.reservas where id = p_reserva;
  if not found or (res.user_id <> auth.uid() and not public.es_admin()) then
    raise exception 'Solo quien reservó o el administrador puede cambiar este partido.';
  end if;
  if p_escalerilla is null then
    raise exception 'Indica si es partido de la escalerilla.';
  end if;
  if p_rival is not null and (p_rival = res.user_id or not exists (select 1 from public.perfiles where id = p_rival)) then
    raise exception 'Elige a otro socio como rival.';
  end if;
  if p_escalerilla and p_rival is null and nom is null then
    raise exception 'Para un partido de escalerilla elige al socio con quien juegas.';
  end if;
  if p_rival is not null and p_rival is distinct from res.rival_id and res.estado = 'confirmada' then
    perform public.validar_un_partido(p_rival, res.fecha, p_reserva, false);
  end if;
  update public.reservas
     set escalerilla = p_escalerilla, rival_id = p_rival, rival_nombre = case when p_rival is null then nom end
   where id = p_reserva;
end;
$function$;
