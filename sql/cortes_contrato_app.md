# Contrato: la app AlusheStore sube sus cortes a Supabase

Documento de traspaso para la sesión que trabaja la app (repo `JalexSamaniego/AlusheStore`).
La parte de Supabase y la web ya existen: `sql/cortes.sql` (tablas + RPC) y la vista
**Estado de cuenta** en `/admin`.

## Qué se sube

Solo el **resumen de cada base** (`CorteEntity` + `CorteVendedorEntity`). Las ventas
individuales **no** salen del teléfono (regla de `IDEAS.md`).

## Llamada

```
POST {SUPABASE_URL}/rest/v1/rpc/subir_corte
apikey: <publishable key>
Authorization: Bearer <access token de SupabaseAuthManager>
Content-Type: application/json

{ "p": { ...corte... } }
```

Respuesta: `{ "ok": true, "corte_id": 12, "duplicado": false, "omitido": false }`.
Marcar `subidoEn` **solo** si `ok == true`. Cualquier otro caso → reintentar después.

## JSON del corte (`p`)

| Campo | Tipo | De dónde sale |
|---|---|---|
| `clave_base` | text, **obligatorio** | `"${base.fechaCreacion}|${base.nombre}"` — fechaCreacion en **ms**, tal cual |
| `sync_uuid` | text | `CorteEntity.syncUuid` |
| `dispositivo` | text | `"X7"`, `"M7"` o `"X3"` (mismo texto que usa el importador web) |
| `base_id_local` | int | `CorteEntity.baseId` |
| `nombre_periodo` | text, **obligatorio** | `CorteEntity.nombrePeriodo` |
| `fecha_inicio` | ISO-8601, **obligatorio** | `CorteEntity.fechaInicio` (ms → ISO UTC) |
| `fecha_cierre` | ISO-8601 \| null | `CorteEntity.fechaCierre` |
| `en_curso` | bool | `false` para cortes de bases cerradas |
| `total_vendido` | number | `totalVendido` |
| `num_ventas` | int | `numVentas` |
| `ticket_promedio` | number | `ticketPromedio` |
| `costo_vendido` | number | `costoVendido` |
| `utilidad_neta` | number | `utilidadNeta` |
| `margen_sobre_costo` | int | `margenSobreCosto` |
| `ventas_con_costo` | int | `ventasConCosto` |
| `ventas_sin_costo` | int | `ventasSinCosto` |
| `valor_inventario_cierre` | number \| null | `valorInventarioCierre` (null en retroactivos) |
| `piezas_inventario_cierre` | int \| null | `piezasInventarioCierre` (null en retroactivos) |
| `es_retroactivo` | bool | true si salió de `generarCorteRetroactivo()` |
| `origen` | text | siempre `"app"` |
| `vendedores` | array | `[{ "vendedor": "Dulce", "total_vendido": 0, "num_ventas": 0 }]` desde `CorteVendedorEntity` |

## Reglas

1. **Idempotente.** Supabase identifica la base por `clave_base` (y por `sync_uuid` si ya existía).
   Subir el mismo corte dos veces actualiza el registro, no duplica.
2. **Convive con el importador web.** Jalex ya puede haber importado los cortes viejos desde los
   respaldos de Drive (`origen = "importado"`). Cuando la app sube el mismo corte, lo **reemplaza**
   (la app manda). Por eso `clave_base` debe armarse exactamente igual: `fechaCreacion` en ms + `|` + nombre.
3. **Historial:** antes de subir, generar con `generarCorteRetroactivo()` los cortes de bases cerradas
   que no tengan corte, para que también suba lo viejo.
4. **Cuándo:** al cerrar una base (`BasesViewModel`) y en `SyncColaWorker` (cada 15 min con red),
   recorriendo `getCortesPendientesDeSubir()`.
5. **Sin red / error:** no pasa nada; queda pendiente y se reintenta.
6. **Aditivo:** no tocar costos ni stock de productos.

## Cómo probar

1. En el X3 emparejado, cerrar una base de prueba.
2. En `/admin` → Estado de cuenta, debe aparecer con origen `app`.
3. Forzar otra subida: debe responder `duplicado: true` y no crear otra fila.
4. Borrar el corte de prueba desde la tabla de "Todos los cortes" (✕).
