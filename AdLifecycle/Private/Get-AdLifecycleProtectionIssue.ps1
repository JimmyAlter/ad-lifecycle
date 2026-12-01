function Get-AdLifecycleProtectionIssue {
    <#
    .SYNOPSIS
        Returns why an account must not be changed by a lifecycle command, or nothing.

    .DESCRIPTION
        Shared guard of the leaver and the mover. In order:

        - RID 500 (built-in Administrator) and RID 502 (krbtgt): always refused.
        - One of -CallerSid (the account running the command, or the -Credential account):
          always refused.
        - Protected accounts, refused unless -Force:
            - adminCount = 1 (is, or was, in a group protected by AdminSDHolder);
            - a member, directly or nested, of a privileged group:
                - domain groups by RID: Domain Admins (512), Schema Admins (518), Enterprise
                  Admins (519), Group Policy Creator Owners (520) and Key Admins (526);
                - BUILTIN groups by SID: Administrators (S-1-5-32-544), Account Operators (548),
                  Server Operators (549), Print Operators (550) and Backup Operators (551);
                - DnsAdmins, which has no fixed RID: matched by name in memberOf only, so
                  only direct membership of a group named DnsAdmins is detected.
              Nested membership comes from the constructed tokenGroups attribute; the
              primaryGroupID and the memberOf DNs of those groups are checked as well.

        The user object must carry SID, PrimaryGroupID, adminCount and tokenGroups. memberOf is
        optional: DNs with the default names and locations of those groups are also matched, as a
        fallback when tokenGroups is not returned.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [object]$User,

        [AllowEmptyCollection()]
        [string[]]$CallerSid = @(),

        [switch]$Force
    )

    $userSid = [string]$User.SID
    $rid = $userSid.Substring($userSid.LastIndexOf('-') + 1)
    if ($rid -eq '500') {
        return 'it is the built-in Administrator account (RID 500)'
    }
    if ($rid -eq '502') {
        return 'it is the krbtgt account (RID 502)'
    }
    if ($userSid -and ($CallerSid | Where-Object { $_ -and $_ -eq $userSid })) {
        return 'it is the account running this command'
    }
    if ($Force) {
        return
    }

    if ([string]$User.adminCount -eq '1') {
        return 'adminCount is 1 (it is, or was, in a protected group such as Domain Admins); review it and use -Force to change it anyway'
    }

    $privilegedRids = @{
        '512' = 'Domain Admins'
        '518' = 'Schema Admins'
        '519' = 'Enterprise Admins'
        '520' = 'Group Policy Creator Owners'
        '526' = 'Key Admins'
    }
    $builtinSids = @{
        'S-1-5-32-544' = 'Administrators'
        'S-1-5-32-548' = 'Account Operators'
        'S-1-5-32-549' = 'Server Operators'
        'S-1-5-32-550' = 'Print Operators'
        'S-1-5-32-551' = 'Backup Operators'
    }
    $found = [System.Collections.Generic.List[string]]::new()
    if ($User.PrimaryGroupID -and $privilegedRids.ContainsKey([string]$User.PrimaryGroupID)) {
        $found.Add($privilegedRids[[string]$User.PrimaryGroupID])
    }
    foreach ($sid in @($User.tokenGroups)) {
        $value = [string]$sid
        if ($builtinSids.ContainsKey($value)) {
            $found.Add($builtinSids[$value])
        } elseif ($value -match '^S-1-5-21-\d+-\d+-\d+-(\d+)$' -and $privilegedRids.ContainsKey($Matches[1])) {
            $found.Add($privilegedRids[$Matches[1]])
        }
    }
    # Default names of the same groups, in case tokenGroups was not returned. DnsAdmins has no
    # well-known SID, so it is only ever matched here, by name and in any container.
    $domainNames = @($privilegedRids.Values | ForEach-Object { [regex]::Escape($_) }) -join '|'
    $builtinNames = @($builtinSids.Values | ForEach-Object { [regex]::Escape($_) }) -join '|'
    foreach ($dn in @($User.MemberOf)) {
        $value = [string]$dn
        if ($value -match ('^CN=({0}),CN=Users,' -f $domainNames) -or $value -match ('^CN=({0}),CN=Builtin,' -f $builtinNames)) {
            $found.Add($Matches[1])
        } elseif ($value -match '^CN=DnsAdmins,') {
            $found.Add('DnsAdmins')
        }
    }
    if ($found.Count -gt 0) {
        $names = @($found | Select-Object -Unique) -join ', '
        return ('it is a member of {0}; review it and use -Force to change it anyway' -f $names)
    }
}
