# SHAM TV

SHAM TV — Movies, Series and Live TV.

## Android identity
- Application ID / namespace: `com.shamtv.app`
- Flutter package: `sham_tv`
- OAuth deep-link callback: `shamtv://login-callback`

## Backend connection
The previous ShamFlix Supabase project credentials have been removed. Connect the new SHAM TV backend with these Dart build definitions:

```bash
flutter build apk --release \
  --dart-define=SUPABASE_URL=https://YOUR_PROJECT.supabase.co \
  --dart-define=SUPABASE_PUBLISHABLE_KEY=YOUR_PUBLISHABLE_KEY \
  --dart-define=SUPABASE_OWNER_USER_ID=YOUR_OWNER_USER_ID
```

Add `shamtv://login-callback` to the new authentication provider's allowed redirect URLs. Configure Google OAuth credentials and Android signing for the new application ID before publishing.

The database schema and Supabase Edge Functions must be provisioned in the new backend before enabling production sign-in and content services.
