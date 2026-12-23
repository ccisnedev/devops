# ADR 0025: Invoke-OraSchema, despliegue declarativo de Oracle con comparación propia

**Estado:** Propuesto (2026-12-23)

**Relacionada con:** ADR 0002 (taxonomía Plan/Apply), ADR 0009 (paridad entre plan y apply),
ADR 0011 (la identidad va en el archivo del proyecto), ADR 0013 (frontera del DBA), ADR 0019
(`Invoke-PgSchema`).

## Contexto

El módulo despliega bases de forma declarativa en SQL Server (`Invoke-SqlPackage`, sobre
sqlpackage) y en PostgreSQL (`Invoke-PgSchema`, sobre pgschema): el repositorio dice cómo debe
quedar la base y la herramienta calcula y aplica la diferencia. Falta Oracle, y la versión que
hay que atender es la 11.2.0.4.

Para Oracle 11g ninguna herramienta lista hace ese trabajo:

- **SQLcl `project` y Liquibase** (`lb generate-schema`): SQLcl 25.3 conecta a 11.2, pero esos
  dos comandos fallan contra el diccionario de 11g. Además Liquibase es un modelo de
  migraciones, no de estado deseado.
- **`DBMS_METADATA_DIFF`**: es el comparador nativo, está instalado en toda base y funciona en
  11g, pero la documentación de licencias de Oracle lo ubica en el Change Management Pack.
  Usarlo sin ese paquete es un hallazgo en una auditoría, y la base no avisa.
- **Una base de planificación** (el método de pgschema: crear el estado deseado en una base
  vacía y comparar dos catálogos) exige una instancia de la misma versión y con las mismas
  opciones que el destino. La única imagen de 11g disponible es XE 11.2.0.2, sin Oracle
  Multimedia y con SYSTEM limitado.

Lo que sí hay: un driver administrado (`Oracle.ManagedDataAccess.Core`) que conecta desde
PowerShell 7 a 11.2.0.4 sin cliente de Oracle instalado, y el diccionario, que se lee con
`SELECT`.

## Decisión

### 1. La comparación es propia y se hace sobre el diccionario

`Invoke-OraSchema` lee las vistas `ALL_*` del esquema y los archivos del repositorio a un mismo
modelo en memoria, y de la comparación de los dos modelos sale el plan. No se invoca
`DBMS_METADATA_DIFF` en ningún caso: así el cmdlet se puede ejecutar contra cualquier base sin
depender de qué paquetes tenga licenciados. Si alguna vez se agrega un modo que lo use, debe ser
explícito y mostrar el aviso de licencia antes de ejecutarlo.

### 2. El estado deseado se obtiene leyendo los archivos

No hay base de planificación. Un archivo por objeto, con la sentencia que lo crea:

| Objeto | Cómo se lee | Cómo se compara |
|---|---|---|
| Paquete, cuerpo, procedimiento, función, trigger, tipo | La sentencia completa, hasta la última línea con solo `/` | El texto, sin la cabecera `CREATE OR REPLACE ... nombre`, contra `ALL_SOURCE` |
| Vista | La sentencia completa | El texto de la consulta contra `ALL_VIEWS` |
| Tabla | Se interpretan columnas y constraints del `CREATE TABLE` | Columna por columna (tipo, valor por omisión, nulos) y constraint por constraint |
| Índice, llave foránea, comentario, secuencia, sinónimo privado | Se interpreta la sentencia | Su definición contra el diccionario |

Un archivo o una sentencia que no se interpreta **detiene el cmdlet antes de conectarse**, con
la lista completa: nunca se despliega una parte del repositorio que sí se entendió.

Las reglas de un archivo son pocas y se comprueban todas al leerlo:

- Es UTF-8. Un archivo en otra codificación se rechaza; no se despliega con letras cambiadas.
- Un objeto PL/SQL por archivo, terminado en una línea con solo `/`. Sin esa línea, o con un
  segundo objeto después, el archivo se rechaza. En el código envuelto se comprueba además la
  longitud que declara su cabecera, para que una `/` que es parte del texto no pase por
  terminador.
- Las sentencias SQL terminan en `;`. Una comilla sin cerrar se rechaza.
- En una columna solo se escriben tipo, `DEFAULT` y `NULL` o `NOT NULL`. Las llaves, los
  `CHECK` y las referencias van como constraint de tabla; las columnas virtuales, un
  `NOT NULL` deshabilitado o sin validar y las tablas particionadas se rechazan.
- Una vista no usa `*` en su lista de columnas: Oracle la guarda con las columnas escritas y
  el archivo nunca coincidiría con el servidor.
- Una sentencia que nombra otro esquema (la tabla de un índice, el objeto de un comentario) se
  rechaza.

La comparación normaliza espacios, mayúsculas y comillas de identificadores, y deja intacto el
contenido de las cadenas. Un índice o un sinónimo escritos a mano, sin comillas y sin el nombre
del esquema, coinciden con lo que guarda el diccionario.

### 3. Qué aplica, qué borra, qué detiene y qué pide script

El comportamiento sigue al de los dos cmdlets hermanos: sqlpackage con
`DropObjectsNotInSource` y `BlockOnPossibleDataLoss`, y pgschema, que borra lo que sobra y lo
lista como riesgo.

- **Crea y modifica:** crear cualquier objeto que falte; reemplazar código y vistas con su
  `CREATE OR REPLACE`; agregar columnas; cambiar tipo, valor por omisión y nulabilidad de una
  columna; agregar constraints, índices y llaves foráneas; cambiar atributos de una secuencia;
  comentarios; habilitar o deshabilitar un trigger, un constraint o una llave foránea. Un
  trigger cuyo archivo no trae `ALTER TRIGGER ... DISABLE` se declara habilitado: si alguien lo
  deshabilitó por fuera, el plan lo habilita.
- **Borra lo que sobra:** un objeto, una columna, un constraint, un índice, una llave foránea o
  un comentario que está en el servidor y no en el repositorio se borra. Es lo que hace
  declarativo al repositorio: quitar un archivo retira el objeto, y lo creado por fuera
  desaparece en el siguiente despliegue. Con `drop_objects_not_in_source: false` en
  `oraschema.yaml` lo que sobra solo se informa.
- **Recrea lo que cambió de definición:** un índice, un constraint o una llave foránea cuya
  definición cambió se borra y se crea de nuevo en el mismo plan.
- **Se detiene ante la pérdida de datos:** antes de mostrar el plan se pregunta al servidor si
  cada tabla que se borraría tiene filas y si cada columna que se borraría tiene valores. Esos
  borrados se muestran como "PÉRDIDA DE DATOS" e **impiden `-Apply`**, sin aplicar nada. Con
  `block_on_data_loss: false` se aplican. Una tabla vacía o una columna sin valores se borra
  sin detenerse.
- **Diferencia manual:** una llave primaria o única cuya definición cambió y que otras llaves
  foráneas referencian, y un índice que respalda un constraint y cambió. Se lista en el plan e
  **impide `-Apply`**: aplicar dejándola sin resolver dejaría la base distinta del repositorio.

Un borrado se escribe sin `PURGE`, sin `CASCADE CONSTRAINTS` y sin `FORCE`. La tabla borrada
va a la papelera de Oracle cuando la base la tiene activa y se recupera con `FLASHBACK TABLE`;
una columna borrada no se recupera. Lo que Oracle no deja borrar porque algo más lo usa (una
tabla referenciada desde otro esquema, por ejemplo) falla con el error de Oracle, y la decisión
queda en quien despliega.

Los pasos de riesgo (todo borrado, cambio de tipo, `NOT NULL`, constraint o índice nuevo sobre
una tabla existente, reemplazo de un tipo) se listan y no se bloquean: el control es la
revisión del plan (ADR 0009). El único bloqueo es la pérdida de datos.

### 4. Cada paso es una sentencia, enviada por el driver

Los archivos no se ejecutan como scripts de SQL*Plus. Cada paso del plan es una sentencia que
el driver envía tal cual, sin sustitución de variables (`&`), sin `DEFINE` y sin que una `/`
dentro del código corte el objeto. Antes del primer paso se fija
`ALTER SESSION SET CURRENT_SCHEMA`, para que el código escrito sin el nombre del esquema se
cree donde corresponde.

Primero van los borrados, de lo dependiente a lo básico: triggers, llaves foráneas, vistas y
sinónimos, índices y constraints, cuerpos, paquetes, funciones y procedimientos, columnas,
tablas y secuencias, tipos. Lo que pertenece a una tabla que se borra (sus índices, sus
constraints, sus llaves foráneas) se va con ella y no tiene paso propio, salvo la llave foránea
hacia otra tabla que también se borra. El cuerpo de un paquete se va con su especificación.

Después van las creaciones y los cambios, por tipo de objeto: tipos, secuencias, tablas, columnas,
constraints, índices, llaves foráneas, comentarios, sinónimos, especificaciones de paquete,
funciones, procedimientos, vistas, cuerpos, triggers y, al final, los índices sobre
expresiones, que pueden llamar a una función del mismo plan. Dentro de un tipo el orden es por
nombre. Una vista que falla porque depende de otra vista del mismo plan se reintenta cuando
terminan las demás; si ninguna avanza, el plan se detiene con el error de Oracle.

### 5. Sin transacción: se verifica después

En Oracle cada DDL confirma solo. No hay deshacer, así que:

- todos los esquemas se planifican antes de aplicar el primero;
- antes de aplicar cada esquema se comprueba que no cambió desde que se mostró su plan (fecha
  del último DDL y cantidad de objetos). Si cambió, el plan se recalcula: se aplica solo si
  sale idéntico al que se mostró; si difiere, a ese esquema no se le aplica nada;
- si un paso falla, el error dice cuál, cuántos quedaron aplicados y qué esquemas ya se
  aplicaron; repetir la orden retoma desde lo que falta;
- al terminar se recompila lo inválido, y el despliegue falla si un objeto que era válido quedó
  inválido, si un objeto que este plan creó o reemplazó no quedó válido, o si un plan nuevo no
  sale vacío. Los objetos que ya estaban inválidos antes y que el plan no tocó son la línea
  base y no cuentan.

### 6. Driver fijado por versión y hash

`Oracle.ManagedDataAccess.Core` se descarga de nuget.org la primera vez, a la carpeta de datos
del usuario, y se usa solo si su SHA-512 coincide con el fijado en el módulo. Cambiar de
versión es un commit. `MACSS_ORACLE_DRIVER` apunta a un DLL ya presente, para un runner sin
salida a internet. No se requiere cliente de Oracle ni `tnsnames.ora`.

### 7. Contrato

- `oraschema.yaml` (versionado): `schemas` con `name` y `path`, y tres claves opcionales:
  `lock_timeout`, `drop_objects_not_in_source` (por omisión `true`) y `block_on_data_loss` (por
  omisión `true`).
- Env file (no versionado): `ORAHOST`, `ORAPORT` (1521 por omisión), `ORASERVICE`, `ORAUSER`,
  `ORAPASSWORD`. `ORASCHEMA` en el env file se rechaza: el esquema es identidad del proyecto
  (ADR 0011).
- Modos `-Init`, `-Plan` (por omisión) y `-Apply`, con `-Schema`, `-EnvFile` y `-AutoApprove`,
  igual que `Invoke-PgSchema`. No hay `-Bootstrap`: crear el usuario dueño del esquema es
  trabajo del DBA.

### 8. Frontera del DBA

El cmdlet no gestiona usuarios, roles, permisos, sinónimos públicos, database links, jobs,
tablespaces ni cláusulas de almacenamiento (ADR 0013). Esas cláusulas tampoco se comparan: una
tabla del repositorio se crea en el tablespace por omisión del esquema.

### 9. Extensible por versión

Lo que depende de la versión de Oracle está en un solo lugar: las consultas al diccionario
(`Get-OraSchemaCatalogQuery`, que recibe la versión del servidor). El modelo, la lectura de
archivos y la comparación no cambian. Atender una versión nueva es agregar ahí las consultas
de lo que esa versión incorpora (por ejemplo columnas de identidad desde 12c).

## Consecuencias

- Oracle se despliega con la misma orden y la misma taxonomía que SQL Server y PostgreSQL, a
  mano y en CI.
- No depende de ninguna opción licenciada de Oracle ni de software de Oracle instalado.
- **Límite:** requiere PowerShell 7.4 o superior; el resto del módulo sigue cargando en 5.1.
- **Límite:** la comparación entiende lo que entiende. Tablas particionadas, columnas
  virtuales, vistas materializadas, clases Java, colas y cualquier sentencia que no reconoce se
  rechazan al leer el repositorio, no se despliegan a medias.
- **Límite:** de una tabla se comparan columnas y constraints. Que sea temporal o esté
  organizada por índice se respeta al crearla, pero un cambio de ese atributo en una tabla que
  ya existe no aparece en el plan.
- **Límite:** el orden de los pasos es por tipo de objeto, no por dependencia real. Cubre los
  casos comunes y el reintento de vistas; una dependencia que el orden no cubre hace fallar el
  paso con el error de Oracle, y repetir la orden retoma.
- **Límite:** renombrar una columna o una tabla se ve como una nueva más una sobrante: el plan
  crea la nueva y borra la anterior, y si la anterior tiene datos el bloqueo lo detiene. El
  renombrado se hace con un script manual antes de cambiar el archivo.
- **Límite:** el repositorio debe salir de la base que se va a desplegar. Contra una base con
  objetos que el repositorio no tiene, el primer plan los borra; para una primera comparación
  sirve `drop_objects_not_in_source: false`, que los lista sin tocarlos.
- **Límite:** la pérdida de datos se mide en tablas y columnas. Borrar una secuencia pierde su
  posición y no se bloquea; aparece como paso de riesgo.
- **Límite:** Oracle rechaza cambiar el tipo de una columna que un índice sobre función usa
  (ORA-30556). Se resuelve en dos despliegues: quitar el índice del repositorio y aplicar,
  luego cambiar la columna y volver a declarar el índice.
- **Límite:** el código envuelto (`wrapped`) se compara y se despliega como texto, pero no se
  puede leer ni revisar en un PR.
- **Límite:** sin transacción, un fallo a mitad deja el esquema en un estado intermedio. El
  cmdlet lo informa y permite retomar; no lo deshace.
- **Límite:** la comprobación de que el esquema no cambió entre el plan y la aplicación no es
  un candado: dos despliegues simultáneos sobre el mismo esquema no están protegidos.
- La lista de riesgo es una heurística; no sustituye la lectura del plan.

## Requisitos verificables

`test/InvokeOraSchema.container.test.ps1` los comprueba contra un Oracle 11g real:

1. `-Apply` sobre un esquema vacío crea todos los objetos y quedan válidos.
2. `-Plan` inmediatamente después sale sin cambios.
3. Tras editar archivos, `-Plan` muestra cada cambio y no modifica la base; `-Apply` los aplica
   y el plan vuelve a salir vacío.
4. Lo creado por fuera y sin datos (tabla, columna, índice, constraint, llave foránea,
   secuencia, vista, sinónimo, función, paquete, trigger, comentario) se borra, y el plan
   siguiente sale vacío. Con `drop_objects_not_in_source: false` se informa y sigue existiendo.
5. Una diferencia manual (una llave primaria referenciada que cambia) impide `-Apply` sin
   aplicar nada.
6. Un cuerpo de paquete que no compila hace fallar `-Apply`, también cuando ese cuerpo ya
   estaba inválido antes.
7. `ORASCHEMA` en el env file se rechaza.
8. Una función, una vista que depende de otra y un índice sobre esa función, todos nuevos en
   el mismo plan, se crean en un orden que funciona y el plan siguiente sale vacío.
9. Un trigger deshabilitado por fuera aparece en el plan y `-Apply` lo habilita.
10. Una tabla con filas o una columna con valores que se borrarían impiden `-Apply` y los datos
    siguen. Con `block_on_data_loss: false` se aplica y la tabla queda en la papelera.
11. Un índice, un `CHECK` y una llave foránea cuya definición cambió se borran y se crean de
    nuevo.
12. Un objeto cambiado por fuera vuelve a lo que dice el repositorio.
13. Quitar archivos del repositorio borra esos objetos; quitar una función que una vista usa
    hace fallar la verificación, que nombra la vista.
14. Un paso que Oracle rechaza informa cuál fue y cuántos quedaron aplicados; con el archivo
    corregido, repetir la orden retoma.
15. `-EnvFile` elige el servidor, y una clave incorrecta falla sin mostrarla.

`test/OraSchemaHelpers.Tests.ps1` comprueba sin base la lectura de archivos, cada regla de
rechazo, la comparación, los borrados y su orden, la consulta de pérdida de datos, la ejecución
de los pasos (reintento de vistas, fallo de un paso) y que el código no invoca
`DBMS_METADATA_DIFF` ni escribe un borrado con `PURGE`, `CASCADE` o `FORCE`.

