# ProtonPlus Telegram Monitor

Workflow liviano de GitHub Actions que consulta exclusivamente las GitHub Releases oficiales de [Vysp3r/ProtonPlus](https://github.com/Vysp3r/ProtonPlus) y envía un mensaje de Telegram por cada Release estable nueva.

## Qué hace

- Se ejecuta una vez al día a las 15:17 UTC (12:17 de Argentina, UTC-3) y también se puede ejecutar manualmente.
- Consulta `GET https://api.github.com/repos/Vysp3r/ProtonPlus/releases`, con paginación de 100 elementos.
- No consulta Git tags ni otras fuentes.
- Acepta únicamente elementos con `draft == false` y `prerelease == false`, y aplica un filtro adicional para sufijos/palabras como `alpha`, `beta`, `rc`, `preview`, `nightly`, `dev` y `snapshot`.
- Ordena las Releases por fecha de publicación y encuentra el tag registrado en el archivo de estado.
- Recorre todas las páginas. Si el tag guardado ya no existe en el historial de Releases, falla de forma segura: no envía mensajes y no cambia el estado.
- Envía cada versión nueva de la más antigua a la más reciente. Después de recibir `ok: true` y un `message_id` de Telegram, actualiza el marcador en el repositorio.
- Si falla un envío, no avanza el marcador para esa versión; las ejecuciones posteriores podrán reintentarla.
- Usa `GITHUB_TOKEN` solo para consultar/actualizar el estado de este repositorio. La consulta del repositorio público ProtonPlus se hace sin autenticación: el `GITHUB_TOKEN` de Actions está limitado al repositorio que ejecuta el workflow.
- No usa bases de datos, servidores, artefactos, caché ni servicios de terceros adicionales.

## Archivos

```text
protonplus-telegram-monitor/
├── .github/
│   ├── workflows/
│   │   └── protonplus-notify.yml
│   ├── scripts/
│   │   └── notify-protonplus.sh
│   └── protonplus-last-release
└── README.md
```

## Estado inicial

El archivo `.github/protonplus-last-release` comienza con `v0.6.10`, que era la Release estable más reciente verificada el 14 de diciembre de 2026. La primera ejecución no notificará esa versión ni las anteriores. Las versiones estables publicadas después de ese tag se notificarán.

Si antes de instalarlo aparece otra Release estable, se notificará también porque todavía no figura como notificada en el archivo de estado.

## Configuración necesaria

En **Settings → Secrets and variables → Actions**, crear estos Repository secrets:

- `TELEGRAM_BOT_TOKEN`
- `TELEGRAM_CHAT_ID`

No escribas esos valores en el código, el README ni el archivo de estado.

En **Settings → Actions → General → Workflow permissions**, permitir permisos de lectura y escritura para `GITHUB_TOKEN`. El workflow declara además `permissions: contents: write`, que es el permiso mínimo necesario para confirmar cada tag notificado en el archivo de estado.

## Ejecución manual

En la pestaña **Actions**, seleccionar **ProtonPlus - Telegram release monitor**, pulsar **Run workflow** y confirmar. Si no hay versiones estables posteriores al marcador, la ejecución termina correctamente sin enviar nada a Telegram.

## Detalles y límites importantes

- `schedule` se ejecuta según la hora UTC, pero GitHub puede retrasar un cron cuando hay carga elevada. En repositorios públicos, GitHub puede deshabilitar los workflows programados después de 60 días sin actividad en el repositorio; revisá la pestaña Actions si deja de ejecutarse.
- Los runners estándar alojados por GitHub para repositorios públicos son gratuitos y no consumen los minutos incluidos del plan. Este proyecto usa `ubuntu-latest`, no usa runners grandes y no genera artefactos ni caché.
- Los envíos a Telegram y la escritura del estado en GitHub no forman una transacción única. El script guarda el marcador después de cada confirmación de Telegram, lo que evita repetir versiones anteriores cuando una versión posterior falla. Como en cualquier integración de dos APIs, si Telegram acepta un mensaje pero la respuesta se pierde, o GitHub no puede guardar el estado después de un envío confirmado, podría ocurrir un reenvío en la siguiente ejecución.
