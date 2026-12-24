# FlowcyCut agent guide

`website/` has its own `AGENTS.md`; follow that one for website changes.

## Service endpoints

- **Flowcy is always `https://flowcy.dev`, in Debug and Release**, on macOS, iOS
  and in `filmstudio-core`. Never point it at localhost by default. This is an
  exception to any general "Debug uses localhost" rule.
- It is set in `film-workflow/config/Base.xcconfig` (`APP_FLOWCY_BASE_URL`), with
  matching fallbacks in `BackendConfig.swift` and `FilmProtocol.defaultFlowcyURL`.
  Don't override it in `Debug.xcconfig` or behind `#if DEBUG`.
- For a one-off run of the core CLI against another server, set
  `FLOWCY_BASE_URL` or pass `--flowcy-base-url`. Don't commit such an override.
- The FlowcyCut backend (`APP_API_BASE_URL`, `APP_WEB_BASE_URL`) is a different
  service: `localhost:3000` in Debug, `filmstudio.rxlab.app` in Release.

Debug builds therefore use real accounts and spend real plan usage. Stub Flowcy
in automated tests instead of calling it.

## iPhone and iPad

- The assistant in `iOS/FilmStudio/Agent/` may only use Flowcy models or Apple's
  Foundation Models. Don't add custom endpoints, API keys or command-line agents.
- Never fall back from one to the other automatically.
- `film-workflow.xcodeproj` links to `iOS/FilmStudio.xcodeproj`. The
  `FlowcyCutMobile` scheme builds the iOS app; `FlowcyCut` is Mac only. Keep that link.
- `iOS/FilmStudio.xcodeproj` is generated. Edit `iOS/project.yml`, then run
  `xcodegen generate --spec iOS/project.yml`.
- The iOS app compiles files from `Packages/RxFilmCore` directly, so changes
  there must build for both platforms.
