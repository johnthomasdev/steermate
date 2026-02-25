Run these commands:

- `docker compose up -d` to run backend and database
  After connecting to mobile:
- `adb devices`
- `adb reverse tcp:8000 tcp:8000`
- `cd mobile`
- `flutter run --dart-define=API_BASE_URL=http://127.0.0.1:8000`
