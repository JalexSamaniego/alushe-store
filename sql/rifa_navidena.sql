-- ════════════════════════════════════════════════════════════
-- Alushe Store — Rifa Navideña (alushe.store/rifanavidena)
-- Córrelo UNA vez en: Supabase → SQL Editor → New query → Run
-- Conecta la página pública de registro directo con /admin/dinamicas
-- sin exponer teléfonos de clientes al público.
-- ════════════════════════════════════════════════════════════

-- 1) Columnas adicionales en boletos (compatibles con /admin/dinamicas)
alter table public.boletos
  add column if not exists red_social      text,
  add column if not exists punto_entrega   text,
  add column if not exists compra_reciente text,
  add column if not exists creado          timestamptz not null default now();

-- 2) Configuración pública de la Rifa Navideña (editable desde /admin/dinamicas)
create table if not exists public.rifa_config (
  slug         text primary key,
  dinamica_id  bigint references public.dinamicas(id) on delete set null,
  activa       boolean not null default true,
  edicion      text not null default 'Edición 2026',
  titulo       text not null default 'Gran Rifa Navideña Alushe',
  subtitulo    text not null default 'Gracias por acompañarnos todo el año. Regístrate en menos de 1 minuto, personaliza tu Boleto Dorado y participa en nuestra ruleta navideña en vivo.',
  fecha_sorteo timestamptz not null default '2026-12-24T20:00:00-06:00',
  cupo_max     int not null default 200,
  premios      jsonb not null default '[]'::jsonb,
  actualizado  timestamptz not null default now()
);

alter table public.rifa_config enable row level security;

drop policy if exists "rifa_config lectura publica"       on public.rifa_config;
drop policy if exists "rifa_config escritura autenticada" on public.rifa_config;

create policy "rifa_config lectura publica"
  on public.rifa_config for select using (true);

create policy "rifa_config escritura autenticada"
  on public.rifa_config for all to authenticated
  using (true) with check (true);

-- Realtime para reflejar cambios de premios/cupo/estado al instante
do $$
begin
  alter publication supabase_realtime add table public.rifa_config;
exception when duplicate_object then
  null;
end $$;

-- 3) Helper: normaliza WhatsApp a últimos 10 dígitos para evitar duplicados
--    ("618 123 4567", "+52 6181234567" y "526181234567" -> "6181234567")
create or replace function public.normalizar_whatsapp(p_tel text)
returns text
language plpgsql
immutable
as $$
declare
  v_digits text;
begin
  v_digits := regexp_replace(coalesce(p_tel, ''), '\D', '', 'g');
  if length(v_digits) = 12 and left(v_digits, 2) = '52' then
    v_digits := right(v_digits, 10);
  elsif length(v_digits) = 13 and left(v_digits, 3) = '521' then
    v_digits := right(v_digits, 10);
  end if;
  return v_digits;
end
$$;

-- 4) RPC pública segura: estado de la rifa (config + conteo + últimos registros anonimizados)
--    NO expone teléfonos ni datos privados.
create or replace function public.obtener_estado_rifa(p_slug text default 'rifanavidena')
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_cfg       public.rifa_config%rowtype;
  v_din_est   text;
  v_count     int := 0;
  v_recientes jsonb := '[]'::jsonb;
  v_abierta   boolean := false;
begin
  select * into v_cfg from public.rifa_config where slug = p_slug;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'Rifa no configurada');
  end if;

  if v_cfg.dinamica_id is not null then
    select estado into v_din_est from public.dinamicas where id = v_cfg.dinamica_id;
    select count(*)::int into v_count from public.boletos where dinamica_id = v_cfg.dinamica_id;

    select coalesce(jsonb_agg(item), '[]'::jsonb)
    into v_recientes
    from (
      select jsonb_build_object(
        'nombre_corto',
          case
            when array_length(regexp_split_to_array(trim(coalesce(comprador,'Cliente')), '\s+'), 1) >= 2 then
              (regexp_split_to_array(trim(comprador), '\s+'))[1] || ' ' ||
              left((regexp_split_to_array(trim(comprador), '\s+'))[2], 1) || '.'
            else
              trim(coalesce(comprador, 'Cliente'))
          end,
        'zona', coalesce(nullif(trim(punto_entrega), ''), 'Durango'),
        'folio', case when numero is not null then '#NAV-' || lpad(numero::text, 3, '0') else null end
      ) as item
      from public.boletos
      where dinamica_id = v_cfg.dinamica_id
      order by id desc
      limit 10
    ) sub;
  end if;

  v_abierta := v_cfg.activa
               and v_cfg.dinamica_id is not null
               and coalesce(v_din_est, 'activa') = 'activa'
               and now() < v_cfg.fecha_sorteo   -- cierra solo al terminar el contador
               and (v_cfg.cupo_max <= 0 or v_count < v_cfg.cupo_max);

  return jsonb_build_object(
    'ok',          true,
    'abierta',     v_abierta,
    'registrados', v_count,
    'recientes',   v_recientes,
    'config', jsonb_build_object(
      'slug',         v_cfg.slug,
      'dinamica_id',  v_cfg.dinamica_id,
      'activa',       v_cfg.activa,
      'edicion',      v_cfg.edicion,
      'titulo',       v_cfg.titulo,
      'subtitulo',    v_cfg.subtitulo,
      'fecha_sorteo', v_cfg.fecha_sorteo,
      'cupo_max',     v_cfg.cupo_max,
      'premios',      v_cfg.premios
    )
  );
end
$$;

-- 5) RPC pública segura: registra participante con anti-duplicados por WhatsApp y folio secuencial
create or replace function public.registrar_participante_rifa(
  p_slug            text,
  p_nombre          text,
  p_whatsapp        text,
  p_red_social      text default null,
  p_punto_entrega   text default null,
  p_compra_reciente text default null
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_cfg       public.rifa_config%rowtype;
  v_din       public.dinamicas%rowtype;
  v_nombre    text;
  v_wa_norm   text;
  v_dup       record;
  v_count     int;
  v_next_num  int;
  v_folio     text;
begin
  v_nombre  := left(trim(coalesce(p_nombre, '')), 80);
  v_wa_norm := public.normalizar_whatsapp(p_whatsapp);

  if length(v_nombre) < 2 then
    return jsonb_build_object('ok', false, 'error', 'Escribe tu nombre completo.');
  end if;

  if length(v_wa_norm) <> 10 then
    return jsonb_build_object('ok', false, 'error', 'Ingresa un número de WhatsApp válido de 10 dígitos.');
  end if;

  select * into v_cfg from public.rifa_config where slug = p_slug for update;
  if not found or v_cfg.dinamica_id is null then
    return jsonb_build_object('ok', false, 'error', 'La rifa no está disponible en este momento.');
  end if;

  select * into v_din from public.dinamicas where id = v_cfg.dinamica_id for update;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'Dinámica vinculada no encontrada.');
  end if;

  -- Revisar si este WhatsApp ya está registrado (devuelve su boleto existente)
  select id, numero, comprador, contacto
  into v_dup
  from public.boletos
  where dinamica_id = v_cfg.dinamica_id
    and public.normalizar_whatsapp(contacto) = v_wa_norm
  limit 1;

  if found then
    v_folio := '#NAV-' || lpad(coalesce(v_dup.numero, v_dup.id)::text, 3, '0');
    select count(*)::int into v_count from public.boletos where dinamica_id = v_cfg.dinamica_id;
    return jsonb_build_object(
      'ok',          false,
      'duplicado',   true,
      'folio',       v_folio,
      'numero',      coalesce(v_dup.numero, v_dup.id),
      'comprador',   v_dup.comprador,
      'whatsapp',    v_wa_norm,
      'registrados', v_count,
      'mensaje',     'Este WhatsApp ya tiene un Boleto Dorado registrado. ¡Aquí lo recuperamos para ti!'
    );
  end if;

  if not v_cfg.activa or coalesce(v_din.estado, 'activa') <> 'activa'
     or now() >= v_cfg.fecha_sorteo then   -- cierra solo al terminar el contador
    return jsonb_build_object('ok', false, 'cerrada', true, 'error', 'Los registros para esta rifa ya cerraron.');
  end if;

  select count(*)::int into v_count from public.boletos where dinamica_id = v_cfg.dinamica_id;
  if v_cfg.cupo_max > 0 and v_count >= v_cfg.cupo_max then
    return jsonb_build_object('ok', false, 'lleno', true, 'error', '¡Cupo lleno! Se agotaron los boletos disponibles.');
  end if;

  -- Calcular siguiente folio disponible
  if v_din.tipo = 'numerada' and coalesce(v_din.total_boletos, 0) > 0 then
    select gs into v_next_num
    from generate_series(1, greatest(v_din.total_boletos, v_cfg.cupo_max)) as gs
    where not exists (
      select 1 from public.boletos b
      where b.dinamica_id = v_cfg.dinamica_id and b.numero = gs
    )
    order by gs
    limit 1;
  end if;

  if v_next_num is null then
    select coalesce(max(numero), 0) + 1 into v_next_num
    from public.boletos
    where dinamica_id = v_cfg.dinamica_id;
  end if;

  insert into public.boletos (
    dinamica_id, numero, comprador, contacto, estado,
    red_social, punto_entrega, compra_reciente
  ) values (
    v_cfg.dinamica_id,
    v_next_num,
    v_nombre,
    v_wa_norm,
    'pagado',
    nullif(left(trim(coalesce(p_red_social, '')), 60), ''),
    nullif(left(trim(coalesce(p_punto_entrega, '')), 80), ''),
    nullif(left(trim(coalesce(p_compra_reciente, '')), 120), '')
  );

  v_folio := '#NAV-' || lpad(v_next_num::text, 3, '0');
  v_count := v_count + 1;

  return jsonb_build_object(
    'ok',          true,
    'folio',       v_folio,
    'numero',      v_next_num,
    'comprador',   v_nombre,
    'whatsapp',    v_wa_norm,
    'registrados', v_count
  );
end
$$;

grant execute on function public.obtener_estado_rifa(text) to anon, authenticated;
grant execute on function public.registrar_participante_rifa(text, text, text, text, text, text) to anon, authenticated;

-- 6) Seed automático: crea la dinámica "Rifa Navideña 2026" y su configuración inicial si no existen
do $$
declare
  v_din_id bigint;
begin
  if not exists (select 1 from public.rifa_config where slug = 'rifanavidena') then
    select id into v_din_id
    from public.dinamicas
    where lower(nombre) like '%rifa navide%'
    order by id desc
    limit 1;

    if v_din_id is null then
      insert into public.dinamicas (nombre, premio, tipo, total_boletos, precio_boleto, estado)
      values (
        'Rifa Navideña 2026',
        'Mega Caja Navideña + Premios Especiales',
        'lista',
        0,
        0,
        'activa'
      )
      returning id into v_din_id;
    end if;

    insert into public.rifa_config (
      slug, dinamica_id, activa, edicion, titulo, subtitulo, fecha_sorteo, cupo_max, premios
    ) values (
      'rifanavidena',
      v_din_id,
      true,
      'Edición 2026',
      'Gran Rifa Navideña Alushe',
      'Gracias por acompañarnos todo el año. Regístrate en menos de 1 minuto, personaliza tu Boleto Dorado y participa en nuestra ruleta navideña en vivo.',
      '2026-12-24T20:00:00-06:00',
      200,
      '[
        {
          "rank": "🏆 1er Lugar",
          "titulo": "Mega Caja Navideña",
          "descripcion": "Selección sorpresa de nuestros artículos top del año.",
          "img": "https://raw.githubusercontent.com/JalexSamaniego/alushe-store/master/assets/images/catalogo/rifa_caja_misteriosa.jpg",
          "featured": true
        },
        {
          "rank": "🥈 2do Lugar",
          "titulo": "Bocina Bluetooth",
          "descripcion": "Sonido potente y luces LED para tus posadas.",
          "img": "https://raw.githubusercontent.com/JalexSamaniego/alushe-store/master/assets/images/catalogo/bocinas_bluetooth.jpg",
          "featured": false
        },
        {
          "rank": "🥉 3er Lugar",
          "titulo": "Audífonos Wireless",
          "descripcion": "Estuche recargable, ligeros y listos para llevar.",
          "img": "https://raw.githubusercontent.com/JalexSamaniego/alushe-store/master/assets/images/catalogo/aud_fonos_inal_mbricos_bluetooth.jpg",
          "featured": false
        },
        {
          "rank": "✨ Extra",
          "titulo": "Mochila de Piel",
          "descripcion": "Diseño elegante y súper práctica para el día a día.",
          "img": "https://raw.githubusercontent.com/JalexSamaniego/alushe-store/master/assets/images/catalogo/mochilas_de_mujer_de_piel.jpg",
          "featured": false
        }
      ]'::jsonb
    );
  end if;
end $$;

-- Verificación rápida:
-- select public.obtener_estado_rifa('rifanavidena');
