-- ════════════════════════════════════════════════════════════════
-- CORTES — el dinero real de cada base (periodo) de la app AlusheStore
--
-- Solo se guardan TOTALES por base y por vendedor. Las ventas
-- individuales nunca salen del teléfono (regla de IDEAS.md).
--
-- Dos orígenes alimentan esta tabla:
--   · 'importado' → el importador web lee los base_*.json de Drive en el
--                   navegador y sube solo los totales.
--   · 'app'       → la app sube sus cortes al cerrar cada base (fase 2b).
--
-- Llave para no duplicar: clave_base = '<fechaCreacion en ms>|<nombre>'
-- de la base. La calculan igual la web y la app, así que si la app sube
-- un corte que ya se importó, actualiza el mismo registro.
--
-- Es aditivo: no toca productos, stock ni costos. Se puede correr
-- varias veces sin romper nada.
-- ════════════════════════════════════════════════════════════════

-- 1) Tablas
create table if not exists public.cortes (
  id                        bigint generated always as identity primary key,
  clave_base                text        not null unique,
  sync_uuid                 text        unique,
  dispositivo               text,
  base_id_local             bigint,
  nombre_periodo            text        not null,
  fecha_inicio              timestamptz not null,
  fecha_cierre              timestamptz,
  en_curso                  boolean     not null default false,
  total_vendido             numeric(12,2) not null default 0,
  num_ventas                int         not null default 0,
  ticket_promedio           numeric(12,2) not null default 0,
  costo_vendido             numeric(12,2) not null default 0,
  utilidad_neta             numeric(12,2) not null default 0,
  margen_sobre_costo        int         not null default 0,
  ventas_con_costo          int         not null default 0,
  ventas_sin_costo          int         not null default 0,
  valor_inventario_cierre   numeric(12,2),
  piezas_inventario_cierre  int,
  es_retroactivo            boolean     not null default false,
  origen                    text        not null default 'app' check (origen in ('app', 'importado')),
  subido                    timestamptz not null default now(),
  actualizado               timestamptz not null default now()
);
create index if not exists cortes_fecha_inicio_idx on public.cortes (fecha_inicio);

create table if not exists public.corte_vendedores (
  id             bigint generated always as identity primary key,
  corte_id       bigint not null references public.cortes (id) on delete cascade,
  vendedor       text   not null,
  total_vendido  numeric(12,2) not null default 0,
  num_ventas     int    not null default 0,
  unique (corte_id, vendedor)
);
create index if not exists corte_vendedores_corte_idx on public.corte_vendedores (corte_id);

-- 2) Seguridad: solo usuarios con sesión leen; escribir es solo por la función
alter table public.cortes           enable row level security;
alter table public.corte_vendedores enable row level security;

drop policy if exists cortes_select on public.cortes;
create policy cortes_select on public.cortes
  for select to authenticated using (true);

drop policy if exists cortes_delete on public.cortes;
create policy cortes_delete on public.cortes
  for delete to authenticated using (true);

drop policy if exists corte_vendedores_select on public.corte_vendedores;
create policy corte_vendedores_select on public.corte_vendedores
  for select to authenticated using (true);

revoke all on public.cortes, public.corte_vendedores from anon;

-- 3) Subir (o actualizar) un corte con sus vendedores, en una sola transacción
--
-- p = {
--   "clave_base": "1733011200000|Diciembre",   (obligatorio)
--   "sync_uuid": "…" | null,
--   "dispositivo": "X7" | null,
--   "base_id_local": 12 | null,
--   "nombre_periodo": "Diciembre",             (obligatorio)
--   "fecha_inicio": "2026-12-01T06:00:00Z",    (obligatorio, ISO)
--   "fecha_cierre": "2026-12-31T…" | null,
--   "en_curso": false,
--   "total_vendido": 0, "num_ventas": 0, "ticket_promedio": 0,
--   "costo_vendido": 0, "utilidad_neta": 0, "margen_sobre_costo": 0,
--   "ventas_con_costo": 0, "ventas_sin_costo": 0,
--   "valor_inventario_cierre": null, "piezas_inventario_cierre": null,
--   "es_retroactivo": false,
--   "origen": "app" | "importado",
--   "vendedores": [ { "vendedor": "Dulce", "total_vendido": 0, "num_ventas": 0 } ]
-- }
-- Devuelve { ok, corte_id, duplicado, omitido }
--   duplicado = ya existía esa base (se actualizó)
--   omitido   = ya existía un corte cerrado subido por la app y lo que llegó
--               era una importación: el de la app manda y no se toca.
create or replace function public.subir_corte(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_clave   text := nullif(trim(p ->> 'clave_base'), '');
  v_uuid    text := nullif(trim(p ->> 'sync_uuid'), '');
  v_origen  text := coalesce(nullif(p ->> 'origen', ''), 'app');
  v_id      bigint;
  v_prev    public.cortes%rowtype;
begin
  if auth.uid() is null then
    raise exception 'No autorizado';
  end if;
  if v_clave is null or coalesce(trim(p ->> 'nombre_periodo'), '') = '' or p ->> 'fecha_inicio' is null then
    raise exception 'Faltan clave_base, nombre_periodo o fecha_inicio';
  end if;
  if v_origen not in ('app', 'importado') then
    raise exception 'origen inválido: %', v_origen;
  end if;

  select * into v_prev from public.cortes
   where clave_base = v_clave or (v_uuid is not null and sync_uuid = v_uuid)
   order by id limit 1
   for update;

  if found and v_prev.origen = 'app' and v_origen = 'importado' and not v_prev.en_curso then
    return jsonb_build_object('ok', true, 'corte_id', v_prev.id, 'duplicado', true, 'omitido', true);
  end if;

  if found then
    update public.cortes set
      clave_base               = v_clave,
      sync_uuid                = coalesce(v_uuid, sync_uuid),
      dispositivo              = coalesce(nullif(p ->> 'dispositivo', ''), dispositivo),
      base_id_local            = coalesce((p ->> 'base_id_local')::bigint, base_id_local),
      nombre_periodo           = p ->> 'nombre_periodo',
      fecha_inicio             = (p ->> 'fecha_inicio')::timestamptz,
      fecha_cierre             = (p ->> 'fecha_cierre')::timestamptz,
      en_curso                 = coalesce((p ->> 'en_curso')::boolean, false),
      total_vendido            = coalesce((p ->> 'total_vendido')::numeric, 0),
      num_ventas               = coalesce((p ->> 'num_ventas')::int, 0),
      ticket_promedio          = coalesce((p ->> 'ticket_promedio')::numeric, 0),
      costo_vendido            = coalesce((p ->> 'costo_vendido')::numeric, 0),
      utilidad_neta            = coalesce((p ->> 'utilidad_neta')::numeric, 0),
      margen_sobre_costo       = coalesce((p ->> 'margen_sobre_costo')::int, 0),
      ventas_con_costo         = coalesce((p ->> 'ventas_con_costo')::int, 0),
      ventas_sin_costo         = coalesce((p ->> 'ventas_sin_costo')::int, 0),
      valor_inventario_cierre  = coalesce((p ->> 'valor_inventario_cierre')::numeric, valor_inventario_cierre),
      piezas_inventario_cierre = coalesce((p ->> 'piezas_inventario_cierre')::int, piezas_inventario_cierre),
      es_retroactivo           = coalesce((p ->> 'es_retroactivo')::boolean, false),
      origen                   = v_origen,
      actualizado              = now()
    where id = v_prev.id;
    v_id := v_prev.id;
  else
    insert into public.cortes (
      clave_base, sync_uuid, dispositivo, base_id_local, nombre_periodo,
      fecha_inicio, fecha_cierre, en_curso,
      total_vendido, num_ventas, ticket_promedio, costo_vendido, utilidad_neta,
      margen_sobre_costo, ventas_con_costo, ventas_sin_costo,
      valor_inventario_cierre, piezas_inventario_cierre, es_retroactivo, origen
    ) values (
      v_clave, v_uuid, nullif(p ->> 'dispositivo', ''), (p ->> 'base_id_local')::bigint, p ->> 'nombre_periodo',
      (p ->> 'fecha_inicio')::timestamptz, (p ->> 'fecha_cierre')::timestamptz, coalesce((p ->> 'en_curso')::boolean, false),
      coalesce((p ->> 'total_vendido')::numeric, 0), coalesce((p ->> 'num_ventas')::int, 0),
      coalesce((p ->> 'ticket_promedio')::numeric, 0), coalesce((p ->> 'costo_vendido')::numeric, 0),
      coalesce((p ->> 'utilidad_neta')::numeric, 0), coalesce((p ->> 'margen_sobre_costo')::int, 0),
      coalesce((p ->> 'ventas_con_costo')::int, 0), coalesce((p ->> 'ventas_sin_costo')::int, 0),
      (p ->> 'valor_inventario_cierre')::numeric, (p ->> 'piezas_inventario_cierre')::int,
      coalesce((p ->> 'es_retroactivo')::boolean, false), v_origen
    )
    returning id into v_id;
  end if;

  delete from public.corte_vendedores where corte_id = v_id;
  insert into public.corte_vendedores (corte_id, vendedor, total_vendido, num_ventas)
  select v_id,
         coalesce(nullif(trim(x ->> 'vendedor'), ''), 'PRINCIPAL'),
         sum(coalesce((x ->> 'total_vendido')::numeric, 0)),
         sum(coalesce((x ->> 'num_ventas')::int, 0))
    from jsonb_array_elements(coalesce(p -> 'vendedores', '[]'::jsonb)) as x
   group by 2;

  return jsonb_build_object('ok', true, 'corte_id', v_id, 'duplicado', v_prev.id is not null, 'omitido', false);
end
$$;

revoke all on function public.subir_corte(jsonb) from public, anon;
grant execute on function public.subir_corte(jsonb) to authenticated;
