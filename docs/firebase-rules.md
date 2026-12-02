# Firebase rules & security

The firmware writes through the REST API **without a user login**. With the default test-mode rules (`".write": true`) anyone who
knows your database URL can read, overwrite or delete data. Do not publish your real URL or screenshots that show it.

## Recommended
1. Lock down the rules:
```json
{
  "rules": {
    ".read": false,
    ".write": false
  }
}
```
2. Let the ESP32 authenticate with a credential in `FB_AUTH` (appended as `?auth=...`). Use a database secret (if still available in
   *Project settings → Service accounts → Database secrets*) or a short-lived token. The Admin/REST token bypasses rules.
3. Keep `secrets.h` out of git.

The Flutter app does not read Firebase, so closed read rules do not affect it. If you later add a cloud dashboard, give it
read-only access with Firebase Auth.

## Other notes
- `client.setInsecure()` disables TLS certificate validation (saves heap). A MITM could read/alter uploads. Pin a root CA if needed.
- `history.json` is appended every 10th upload (~25 s, or ~2 min when BT teardown is active) while online. Spark plan limit is 1 GB total storage / 10 GB download per month. Prune old
  entries periodically (console, scheduled Cloud Function, or `orderByChild("ts")&limitToFirst`+DELETE).
- Rotate any Wi-Fi password that was ever pasted into chats or commits. If a secret hit git history, rewrite history or rotate it.
