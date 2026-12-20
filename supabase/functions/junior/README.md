# junior — Supabase Edge Function (backup copy)

Live function: project `glvdqdsxcwhynyljdjbm`, function `junior`. This folder is a copy of the deployed code,
kept so the function can be worked on outside the dashboard. No secrets live here — everything comes from
Edge Function secrets (`env(...)`).

Secrets used for phone calls (Twilio): `TWILIO_ACCOUNT_SID`, `TWILIO_API_KEY_SID`, `TWILIO_API_KEY_SECRET`,
`TWILIO_AUTH_TOKEN` (webhook signature check), `TWILIO_FROM`, `DANIEL_PHONE`; optional `MAX_CALLS_PER_DAY` (5),
`QUIET_START` (23), `QUIET_END` (7), `TTS_VOICE` (Google.he-IL-Wavenet-A).

Typecheck: `npx -y deno@latest check index.ts`
