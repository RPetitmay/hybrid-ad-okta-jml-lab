# Hybrid Identity Lifecycle Automation: AD-First Joiner, Mover, Leaver with Okta
 
Active Directory is the source of truth. People are never created, changed or removed by hand in Okta. A ticket-driven PowerShell script makes each change in AD, Okta picks it up through the AD agent, and a read-only API script proves the result.
 
> Fictional company, lab environment. Every user, ticket and domain here is invented (`northgate-lab.local`, `northgate-lab.example`).
 
---
 
## 1. Scenario
 
**Northgate** is a small company that runs Active Directory on-prem and Okta for cloud sign-in. IT handles access changes from helpdesk tickets. Each ticket says who is starting, changing roles or leaving.
 
## 2. Problem
 
Northgate's process is manual, and it has three recurring failures:
 
| Event | What goes wrong today |
|---|---|
| **Joiner** | Accounts are built by hand. Titles, OUs and groups differ from person to person, and new hires wait for access. |
| **Mover** | People get the new role's access but keep the old role's. This is privilege creep. |
| **Leaver** | Offboarding depends on someone remembering every step. Disabled users can keep group memberships, and nobody can show proof of what was done. |
 
The goal: make each change repeatable, ordered, approved, logged and **verifiable**.
 
## 3. Approach
 
```
 CedarDesk ticket (CSV row, approved)
          |
          v
 Invoke-JMLProvisioning.ps1  --->  Active Directory (source of truth)
   (-WhatIf dry run first)               |
                                         |  Okta AD agent, Import Now
                                         v
                                 Okta (Staged / Deactivated users, AD-sourced groups)
                                         |
                                         v
                       Verify-JMLOkta.ps1  (read-only, OAuth private_key_jwt)
                                         |
                                         v
                       Evidence attached, ticket closed in CedarDesk
```
 
Design decisions:
 
- **AD first.** No user is created directly in Okta. Okta profiles and groups are AD-sourced, so Okta's group page says membership "is managed automatically".
- **Fixed order of operations.**
  - Mover: add the new group, remove the old one, set title and department, move the OU, then verify.
  - Leaver: disable the account, move it to `DisabledUsers`, remove all groups, then verify.
- **Dry run first.** The master script supports `-WhatIf`, so each batch is previewed before it changes anything.
- **Read-only verification.** A separate script checks AD and Okta and changes nothing. The Okta API app has the Read-only Administrator role and only the `okta.users.read` and `okta.groups.read` scopes.
- **No secrets in the repo.** The private key lives outside the repository, and `config.local.json` is gitignored.
- **Staged users are deliberate.** The Okta Integrator Free Plan caps active users at about 10, so AD-imported users are left **Staged** instead of being activated. Group membership and profile data are still fully imported and verified.
 
### Environment
 
- Windows Server 2022 domain controller `DC01` on Hyper-V. Forest `northgate-lab.local`, UPN suffix `northgate-lab.example`.
- OUs under `OU=Employees`: CloudEng, Finance, HR, Helpdesk, ITAdmins, Network, Sales, Security, DisabledUsers.
- Groups: `GRP_CloudEng_Users`, `GRP_HR_Users`, `GRP_Helpdesk_Users`, `GRP_Finance_Users`, `GRP_Sales_Users`, `GRP_Security_Users`, `GRP_Network_Users`, `GRP_IT_Admins`.
- Okta Integrator Free Plan with the Okta AD agent. The import is scoped by OU.
 
Setup is described in text only, in [`docs/setup.md`](docs/setup.md). The screenshots in this README are of the lab runs, not the setup.
 
### Repository layout
 
```
data/            joiners.csv, movers.csv, leavers.csv   (tickets ITS-31001 to ITS-31013)
scripts/         Invoke-JMLProvisioning.ps1, Verify-JMLOkta.ps1
service-desk-sim-v3.html   CedarDesk ticket simulator
docs/setup.md    environment setup (text only)
config.example.json        template; real config.local.json is gitignored
screenshots/     evidence, referenced below
```
 
---
 
## 4. Joiner: 5 new hires (ITS-31001 to 31005)
 
Maya Patel (Cloud), Chris Okafor (Security), Lena Fischer (HR), Tom Reyes (Helpdesk, contractor), Aisha Khan (Finance).
 
1. The ticket is opened in CedarDesk in the New state.
   ![joiner ticket](screenshots/01-cedardesk-joiner-ticket.png)
2. Dry run with `-WhatIf` to preview every account and group change.
   ![dry run](screenshots/11-joiner-dryrun-whatif.png)
3. Real run: the accounts are created in the right OU with title, department and role group.
   ![run](screenshots/12-joiner-run-success.png)
4. AD result.
   ![AD after](screenshots/13-joiner-ad-after.png)
5. Okta People after Import Now: the five users appear, sourced from AD.
   ![Okta people](screenshots/14-joiner-okta-people-staged.png)
6. Group membership in Okta, for example Maya Patel in `GRP_CloudEng_Users`.
   ![Okta group](screenshots/15-joiner-okta-group-membership.png)
 
## 5. Mover: 4 role changes (ITS-31006 to 31009)
 
| Ticket | User | From | To |
|---|---|---|---|
| ITS-31006 | Grace Liu | Helpdesk | Network |
| ITS-31007 | Ben Carter | Finance | Sales |
| ITS-31008 | Rosa Diaz | CloudEng | IT Admin |
| ITS-31009 | Noah Kim | HR | Finance |
 
This is the privilege-creep case: the old group must be gone, not just the new one added.
 
1. Before state and ticket.
   ![mover ticket](screenshots/02-cedardesk-mover-ticket.png)
   ![before](screenshots/20-mover-before-groups.png)
2. Dry run, then the real run.
   ![dry run](screenshots/21-mover-dryrun-whatif.png)
   ![run](screenshots/22-mover-run-success.png)
3. AD after: new title, department, OU and a single role group.
   ![AD after](screenshots/23-mover-ad-after.png)
4. Okta shows the updated title.
   ![title](screenshots/24-mover-okta-profile-title.png)
5. Grace Liu is in `GRP_Network_Users` and is no longer in `GRP_Helpdesk_Users`.
   ![added](screenshots/25-mover-okta-group-added.png)
   ![removed](screenshots/25b-mover-okta-group-removed.png)
   ![user groups tab](screenshots/26-mover-okta-user-groups-tab.png)
 
## 6. Leaver: 4 departures (ITS-31010 to 31013)
 
Peter Hughes, Nora Wells, Ian Fox, Sofia Marin.
 
1. Before: accounts enabled, in their OUs, each with a group.
   ![before](screenshots/30-leaver-before-enabled.png)
   ![ticket](screenshots/03-cedardesk-leaver-ticket.png)
2. Dry run, then the real run. Each leaver goes through four stages: disable, move to `DisabledUsers`, remove all groups, verify.
   ![dry run](screenshots/31-leaver-dryrun-whatif.png)
   ![run](screenshots/32-leaver-run-success.png)
3. AD after: `Enabled = False`, in `DisabledUsers`, no group memberships.
   ![AD disabled](screenshots/33-leaver-ad-disabled.png)
4. Okta after Import Now: all four are **Deactivated**.
   ![Okta deactivated](screenshots/34-leaver-okta-deactivated.png)
 
## 7. API verification
 
`Verify-JMLOkta.ps1` reads each CSV row and checks the real state in AD and Okta.
 
- Authenticates to Okta with an API Services app using `private_key_jwt` (RS256 client assertion). Scopes: `okta.users.read`, `okta.groups.read`.
- Joiner and mover checks: Okta status is STAGED or ACTIVE, title matches AD, user is in the new group. Movers must also not be in the old group.
- Leaver checks: Okta status is DEPROVISIONED, the AD account is disabled, and no AD groups remain. A WARN-level check confirms the old group was cleared.
- Read-only. It prints a PASS/FAIL table, masks the key ID and client ID, writes a log to a gitignored folder, and exits 1 on any failure.
 
**Result: 13 of 13 PASS** (5 joiners, 4 movers, 4 leavers).
 
![summary](screenshots/40-api-verify-pass.png)
![detailed](screenshots/41-api-verify-detailed.png)
 
## 8. Ticket closure
 
A CedarDesk ticket can only be closed with approval verified, all four steps run, and evidence attached. Each closed ticket keeps its audit trail.
 
- Joiner ITS-31001, evidence `13`, `15`, `40`
  ![closed joiner](screenshots/60-cedardesk-joiner-closed.png)
- Mover ITS-31006, evidence `23`, `25`, `25b`, `40`
  ![closed mover](screenshots/61-cedardesk-mover-closed.png)
- Leaver ITS-31010, evidence `33`, `34`, `40`
  ![closed leaver](screenshots/62-cedardesk-leaver-closed.png)
 
## 9. Troubleshooting log
 
| Problem | Cause | Fix |
|---|---|---|
| OU name conflict | Duplicate OU naming in the lab domain | Renamed and restructured the OUs under `OU=Employees` |
| Users appeared Staged, not Active | Free plan caps active users, and AD import creates Staged users | Kept Staged on purpose and documented it |
| Deactivated users after an import | Removing an OU from the import scope deactivates its users | Restored the OU in scope, then ran a Full Import |
| Changes not showing in Okta | Incremental import missed them after deleting Okta users | Ran a **Full Import** |
| `not digitally signed` error | Windows blocks downloaded scripts | `Unblock-File` on each downloaded `.ps1` |
| `Private key file not found`, then 401 | `config.local.json` pointed at the wrong key path and an old key ID | Corrected `privateKeyPath`, used the key's own `kid`, and made the script print the HTTP error body |
| Old-group checks named the wrong groups | Stale CSVs on the DC | Copied the current CSVs, re-ran, all PASS |
 
## 10. Results
 
- 13 identity changes run through one repeatable, ordered process: 5 joiners, 4 movers, 4 leavers.
- Zero identities created or changed by hand in Okta.
- Mover old-group removal and leaver full-revocation were checked by API, not just by eye.
- Every change has a ticket, an approval reference and evidence.
 
## 11. Notes and limitations
 
- AD job titles come from a role map in the script and can differ from the CSV role text, for example Cloud Engineer becomes "Cloud Engineer I", Sales Executive becomes "Account Executive", and IT Admin becomes "Systems Administrator".
- The CedarDesk tickets were generated from the CSVs **after** the AD runs (Dec 15) to document and close each change, so their timestamps are Dec 18. The screenshots come from two CedarDesk sittings that day.
- The console output inside CedarDesk, including the sample System Log lines, is illustrative. The real evidence is the AD, Okta and API screenshots.
- Contractor expiry is **not** automated. Tom Reyes is provisioned like any other joiner, and end-date handling is future work.
- App assignments (Slack, Google Workspace and so on) are shown as planned only and are not assigned in this lab.
- Possible next steps: an idempotent re-run test, an AD-versus-Okta reconciliation report, and contractor expiry handling.
 
## Inspiration and differences
 
Inspired by [EvanHYearwood/jml-automation-lab](https://github.com/EvanHYearwood/jml-automation-lab). No code or text was copied. Differences in this lab:
 
- A business scenario and problem statement drive the design.
- An AD-first design, with Okta as a downstream consumer and no direct Okta user creation.
- OAuth `private_key_jwt` API verification of AD and Okta state.
- Ticket workflow with approval, evidence and closure in a CedarDesk simulator.
- Documented troubleshooting and free-plan constraints.
 