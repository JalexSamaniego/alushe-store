-- ═══════════════════════════════════════════════════════════════
-- Archivar productos en lugar de borrarlos
-- ═══════════════════════════════════════════════════════════════
-- Por qué: borrar un producto borra en cascada sus movimientos de
-- inventario (movimientos_inventario.producto_id ... on delete cascade),
-- así que desaparecen sus ventas del panel y de la bitácora, y la app
-- se queda con apartados / movimientos pendientes que apuntan a un id
-- que ya no existe.
--
-- Archivar = ocultarlo del catálogo público y de las listas del admin,
-- conservando la fila y todo su historial. Se puede restaurar.
--
-- Es aditivo: no cambia nada de lo que ya existe. Se corre una vez en
-- el SQL Editor de Supabase.
--
-- Para la app AlusheStore (otra sesión): al leer `productos`, ignorar
-- los que tengan archivado = true en el catálogo del POS / inventario,
-- pero seguir resolviendo su id para ventas y apartados viejos.
-- ═══════════════════════════════════════════════════════════════

alter table public.productos
  add column if not exists archivado    boolean     not null default false,
  add column if not exists archivado_en timestamptz;

create index if not exists productos_archivado_idx
  on public.productos (archivado) where archivado;
