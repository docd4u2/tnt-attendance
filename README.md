# TNT Attendance

Phone web app for TNT chapter VPs to take attendance, enter slip numbers
(outside meetings, referrals, visitors, training, etc.) and the 60-second
winner. It scores member of the month automatically and flags members at
2 unexcused absences or 5 subs for the TNT owner.

Client project: Personal Systems for TNT (Gale). Built by Claude, Dec 2026.

## Pieces

| File | What it is |
| --- | --- |
| `index.html` | The whole app (no build step) |
| `config.js` | Supabase URL + publishable key. Blank = demo mode |
| `supabase/schema.sql` | Tables, PIN-checked functions, Trailblazers roster. Run once |
| `vercel.json` | Hosting headers |

## Setup

1. Supabase (Personal Systems org): new project `client-tnt-attendance`.
2. SQL Editor → paste `supabase/schema.sql` → Run. Save the PINs it prints in LastPass.
3. Put the project URL and publishable key in `config.js`.
4. Vercel (Personal Systems team): Add New → Project → `tnt-attendance` → Deploy.

## Who signs in

- **Chapter VP:** chapter code + chapter PIN. Sees one chapter.
- **Owner (Gale):** owner PIN. Sees every chapter, flags, and can add chapters or reset PINs.

## Rules (change in the `settings` table)

Attendance 1 · outside meeting 2 each · other-chapter visit/sub 1 · training 2 ·
visitor 5 · sponsored member 5 · 60-second winner 1 · referrals tracked, 0 points.
Flags: 2 unexcused absences or 5 subs in the last 6 months.

Open questions for Gale: 60-second winner points, whether socials count as
outside meetings, speed networking (1 or 1 per person), flag window length.

## Security

Tables have row level security with no policies, so the public key can't touch
them. Everything goes through `security definer` functions that check a bcrypt-hashed
PIN first. 10 wrong PINs in 15 minutes locks that code for 15 minutes. Keys or
PINs never go in this repo.
