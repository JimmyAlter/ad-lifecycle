# Leaver and safety guard

Background for `Disable-AdLifecycleUser` and the guard it shares with `Set-AdLifecycleUser`.
`Get-Help Disable-AdLifecycleUser -Full` has the short version.

## Steps

For each user, after one confirmation:

1. Records every current group membership in the result and, with `-ExportPath`, appends it to
   a CSV before anything is changed. If the CSV cannot be written, the user is left untouched.
2. Disables the account. If this fails, nothing else is changed for that user. With
   `-ResetPassword`, then sets a random 64-character password that is not returned, printed or
   logged.
3. Sets the description to `Disabled yyyy-MM-dd by <operator> - ticket <id>`.
4. Removes every group membership except the primary group and Domain Users. Both are matched
   by RID (`primaryGroupID` and 513), not by name, so localized domains work. Memberships are
   read from `memberOf` and `primaryGroupID`, not with `Get-ADPrincipalGroupMembership`, which
   fails for users in groups that contain foreign security principals.
5. Moves the account to `DisabledOU` from the configuration (skipped if it is already there).

Failures in steps 3-5 are reported as errors and listed in the result (`FailedGroups`) without
stopping the remaining steps. `-WhatIf` shows the plan and writes nothing, not even the CSV or
the audit log.

## Re-runs

The leaver can be run again on the same CSV:

| State of the account | What a re-run does |
| --- | --- |
| Enabled, or not in `DisabledOU` | The full offboarding above. |
| Disabled, in `DisabledOU`, only primary group / Domain Users left | Skipped with a warning (`Skipped = True`). Nothing is written. |
| Disabled, in `DisabledOU`, other groups left | Only removes those groups, with a warning. The account is not disabled again, the password is not reset, and the original description, date and ticket are kept. |

The last case is what is left when a previous run failed to remove a group but the move
succeeded. Before 0.4.0 such an account was skipped and kept its groups.

## Safety guard

Checked first, before anything is planned, by both the leaver and the mover.

Always refused, even with `-Force`:

- the built-in Administrator (RID 500) and krbtgt (RID 502);
- the account running the command: the current Windows user, and the `-Credential` account,
  looked up in AD once per run (by UPN, or by `sAMAccountName` for `DOMAIN\name`) and compared
  by SID.

Refused unless `-Force` is used (protected accounts):

- `adminCount = 1` (the account is, or was, in a group protected by AdminSDHolder);
- membership, direct or nested, of one of these groups:

| Group | Matched by |
| --- | --- |
| Domain Admins | RID 512 |
| Schema Admins | RID 518 |
| Enterprise Admins | RID 519 |
| Group Policy Creator Owners | RID 520 |
| Key Admins | RID 526 |
| Administrators | `S-1-5-32-544` |
| Account Operators | `S-1-5-32-548` |
| Server Operators | `S-1-5-32-549` |
| Print Operators | `S-1-5-32-550` |
| Backup Operators | `S-1-5-32-551` |
| DnsAdmins | Name (`CN=DnsAdmins,...` in `memberOf`) |

Nested membership comes from the constructed `tokenGroups` attribute. The `primaryGroupID` and
the `memberOf` DNs with the default names and containers of those groups are checked as well,
as a fallback when `tokenGroups` is not returned.

DnsAdmins has no fixed RID (it is created with the DNS role), so it is matched by name in
`memberOf` only: a direct membership is detected wherever the group lives, a nested one is not.
`adminCount` does not cover it either, because DnsAdmins is not protected by AdminSDHolder.

Every refusal is a `PermissionDenied` error and, when an audit log is configured, one JSON line
with `Applied = false` and the reason in `Refused` (not under `-WhatIf`).
