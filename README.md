# Gather — Event ticketing & QR check-in

A responsive React/Vite event-operations app backed by Supabase Auth and PostgreSQL. Organizers record registrations and online/offline payments, issue secure single-use tickets, manage staff, and export reports. Entry staff use a focused, camera-first scanner. **Ticket checks and check-ins are performed in a PostgreSQL RPC** so concurrent scanners cannot admit the same ticket twice.

## Stack

- React + TypeScript + Vite
- Supabase Auth, PostgreSQL, RLS, database triggers, and Realtime
- `qrcode` + jsPDF ticket creation; `html5-qrcode` camera reader
- Papa Parse CSV import/export

No payment gateway or email/SMS delivery provider is assumed. Payments are recorded and confirmed manually. The app does not claim offline verification: if a scanner is offline, it explicitly refuses to validate tickets.

## Local development

Requirements: Node.js 20+ and a Supabase project (hosted or local).

```sh
npm install
cp .env.example .env.local
# Set VITE_SUPABASE_URL and VITE_SUPABASE_ANON_KEY in .env.local
npm run dev
```

Open the printed Vite URL. For phone-camera testing, use HTTPS (or localhost on the phone itself); browsers block camera access on ordinary remote HTTP. `npm run build` performs a strict TypeScript check and production build.

## Supabase setup (production data is never mocked)

1. Create a Supabase project. In **Authentication → Providers**, keep Email enabled. Turn off public user sign-ups after the initial owner is created. Configure the site's deployed URL under **Authentication → URL Configuration**.
2. Apply both SQL migrations, in order, from the Supabase SQL editor or with Supabase CLI:

   ```sh
   supabase link --project-ref YOUR_PROJECT_REF
   supabase db push
   ```

   The migrations create event, attendee, ticket, payment history, staff profile, check-in and audit tables, RLS policies, capacity checks, automatic ticket issuance for paid registrations, atomic scan/check-in RPCs, and Realtime publication membership.
3. Create the first owner in **Authentication → Users → Add user** (confirm the email). Promote that exact user once in the SQL editor, replacing the email and display name:

   ```sql
   update public.profiles p
   set role = 'admin', display_name = 'Event owner', active = true
   from auth.users u
   where p.id = u.id and lower(u.email) = lower('owner@example.com');
   ```

   All new Auth users default to the least-privileged `scanner` role. Do not enable open public sign-up for an event deployment; admin access is never taken from client-editable user metadata.
4. Deploy the staff-provisioning Edge Function and set its **server-side** secrets. With Supabase CLI:

   ```sh
   supabase functions deploy create-staff
   ```

   Supabase injects `SUPABASE_URL`, `SUPABASE_ANON_KEY`, and `SUPABASE_SERVICE_ROLE_KEY` into the Edge Function runtime. If using a custom runtime, configure those as server-only function secrets. **Never add the service-role key to `.env`, Vite, Vercel, Netlify, source control, or a browser request.** The function validates the caller's session and admin profile before provisioning a scanner-only Auth identity. Its generated temporary password is displayed once after account creation; share it through a private channel.
5. Add `VITE_SUPABASE_URL` and `VITE_SUPABASE_ANON_KEY` from the project API settings to the frontend host. The anon/publishable key is intended for browser use; RLS is the protection boundary. Do not use a service-role key as either variable.
6. Deploy the repository to Vercel or Netlify. `vercel.json` and `public/_redirects` provide the SPA fallback. Add your deployed domain to Supabase Auth's allowed redirect URLs. Camera scanning requires HTTPS in deployed environments.

### Security model

- Admin-only direct table access is enforced with Row Level Security. Scanner profiles can read event configuration only; they cannot list attendees, tickets, payment history, or check-ins.
- The QR payload is a random 256-bit token. It contains no attendee information. Ticket and attendee codes are identifiers, not QR secrets.
- `scan_ticket(event_id, token)` is a restricted, `SECURITY DEFINER` RPC that checks active staff, payment state, cancellation/refund, ticket revocation, and existing entry. A unique check-in constraint plus insert-on-conflict makes the first server transaction win; concurrent later scans receive `used` and the original time.
- Paid attendee inserts/payment updates automatically create one ticket in the database. Existing ticket IDs remain stable; the explicit **Replace QR** action revokes the prior ticket, issues a new ID/token, and audits the replacement.
- Capacity is serialized and enforced in the database on registration inserts and reactivations. Refunded/pending registrations continue to occupy capacity; cancelled registrations do not.
- Payment changes, attendee creation/deletion, ticket replacement, manual check-in, scan check-in and reversals are written to histories/audit records. Reversal is an admin RPC.

## Operating guide

1. Sign in as the bootstrapped administrator. Create the event and set date/time, venue, capacity, categories, and prices.
2. Register guests manually or import a CSV. The CSV needs `name` (or `full_name`) and `phone`; optional headers: `email`, `category`, `payment_method` (`online`/`offline`), `payment_reference`, `amount`, and `payment_status` (`paid`, `pending`, `refunded`, `cancelled`). CSV imports are inserted as records and pass through the same server-side capacity/payment/ticket rules. A paid import gets a ticket; pending/refunded/cancelled registrations do not.
3. Confirm online/offline payment by setting status to **Paid**. Download individual PDFs from the attendee table, use **Download paid tickets** for a combined multi-page PDF, or use attendee details to print, share via the device share sheet, open an email/WhatsApp compose flow, or explicitly revoke/replace a compromised QR. Email and WhatsApp compose flows download the PDF first; attach that file before sending. The app does not send mail or messages itself.
4. Give door staff their scanner email and one-time password. They visit `/scan` (or choose **Open scanner**), sign in, allow camera access, and select the event if needed. Use rear-camera access and keep the scanner device online. Green means the server confirmed and atomically recorded entry. Red/amber results are never treated as successful. A damaged QR can be checked in manually by an administrator from Attendance.
5. Use Attendance to filter checked-in/not-arrived guests and ticket categories, identify staff/time, export CSV, or reverse an accidental check-in. Reversals are audited.

## Exports and event limitations

- Attendee and attendance exports are UTF-8 CSV, usable in Excel/Sheets. Ticket PDFs are generated client-side from the authenticated admin-only ticket record; they contain the QR token but are only available to admins.
- Tickets are generated automatically on payment confirmation. Bulk ticket action downloads all paid tickets for the selected event in one multi-page PDF.
- Share support uses the operating-system file share sheet where supported; on desktop, email/WhatsApp compose is opened after the PDF download and the organizer attaches the PDF. Actual email/WhatsApp delivery requires the organizer to send the composed message. No payment gateway, bulk email service, SMS, true offline scanning, or automatic message delivery is included.
- Staff scanner access is event-workspace-wide in this version (not assigned per category/device). Scanner devices need internet at the point of scan. Local browser storage is not used to make admission decisions.
- Event logo/banner is stored as an optional URL setting; ticket PDFs use a consistent branded layout and do not fetch arbitrary remote images into the PDF.

## Verification

Run `npm run build` for TypeScript and production bundle validation. The database migration contains the concurrency and policy controls; exercise the hosted project with the deployment checklist below before doors open:

- Create paid offline and online registrations; confirm tickets appear; verify pending/refunded/cancelled cases are refused.
- Scan a valid QR, scan it again, and scan a random QR. Confirm the second scan reports the original check-in time.
- From two separate signed-in devices, scan the **same** paid QR at nearly the same time; exactly one should return valid and the other already used. Repeat with two different paid tickets.
- Sign in with a scanner account and verify `/` does not expose the admin dashboard or attendee list. Deactivate it from the admin session and confirm the next server validation is denied.
- Disconnect a scanner from the internet; confirm it shows Offline and never displays a green result. Reconnect and scan again.
- Export attendance and compare names, IDs, scanner, and timestamp with the database and dashboard.
- Test camera permission and scanning over HTTPS on a current Android Chrome and iOS Safari device.

End-to-end tests requiring a real Supabase project, configured Auth users, HTTPS camera permission, and two physical scanner sessions cannot be honestly simulated in this checkout. Do not announce event readiness until those deployment checks pass.
