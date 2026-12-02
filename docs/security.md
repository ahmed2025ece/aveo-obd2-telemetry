# Security checklist before publishing
- [ ] `secrets.h` is not tracked (`git status`)
- [ ] No real SSID/password/Firebase URL in code, README or screenshots
- [ ] Firebase rules are not open for writing
- [ ] Wi-Fi password rotated if ever shared
- [ ] AP password changed from the default
See [firebase-rules.md](firebase-rules.md).
