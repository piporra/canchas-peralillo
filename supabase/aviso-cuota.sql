-- Aviso de cuota: ¿el socio que inició sesión tiene pagado el mes indicado?
create or replace function public.mi_cuota(p_mes date)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.cuotas c where c.perfil_id = auth.uid() and c.mes = date_trunc('month', p_mes)::date);
$$;
revoke execute on function public.mi_cuota(date) from public, anon;
grant execute on function public.mi_cuota(date) to authenticated;
