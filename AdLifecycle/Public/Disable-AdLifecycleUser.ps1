function Disable-AdLifecycleUser {
    <#
    .SYNOPSIS
        Offboards an Active Directory user (leaver): disable, record and strip groups, tag, move.

    .DESCRIPTION
        After one confirmation per user: records every group membership (in the result and,
        with -ExportPath, in a CSV written before any change), disables the account, sets the
        description to "Disabled yyyy-MM-dd by <operator> - ticket <id>", removes every group
        except the primary group and Domain Users (matched by RID), and moves the account to
        DisabledOU. If the CSV cannot be written or disabling fails, nothing else is changed.

        Refused without changes: the built-in Administrator, krbtgt and the account running the
        command (or the -Credential account); protected accounts unless -Force. A re-run skips
        an account that is fully offboarded, and only removes the groups left over on one that
        is disabled and in DisabledOU but still has memberships.

        Requires the ActiveDirectory module (RSAT). Steps, the safety guard and re-runs are
        explained in docs/leaver.md.

    .PARAMETER Identity
        The user to offboard: sAMAccountName, DN, GUID or SID. Accepts pipeline input, including
        Get-ADUser output and Import-Csv rows with a SamAccountName column.

    .PARAMETER Ticket
        Ticket or request id (letters, digits and # . / - _; up to 64 characters). Written into
        the description, the CSV and the audit log.

    .PARAMETER ConfigPath
        Path to the .psd1 configuration file. See examples/lifecycle.config.psd1.

    .PARAMETER Server
        Domain controller for every read and write. By default one writable DC is discovered
        and pinned for the whole run.

    .PARAMETER Credential
        Account to connect to Active Directory as. Defaults to the current user.

    .PARAMETER ExportPath
        Optional CSV file to append the recorded memberships to (UTF-8). Created if missing.

    .PARAMETER Force
        Allows offboarding protected accounts (docs/leaver.md). Never lifts the refusal of the
        built-in Administrator, krbtgt or your own account, and does not skip the confirmation.

    .PARAMETER ResetPassword
        After disabling, reset the password to a random 64-character value that is discarded.

    .PARAMETER LogPath
        Optional audit log file (JSON Lines); overrides LogPath from the configuration. Changes
        and refusals are logged; nothing is logged under -WhatIf.

    .EXAMPLE
        Disable-AdLifecycleUser -Identity jpena -Ticket INC-4821 -ConfigPath .\lifecycle.config.psd1 -WhatIf

        Shows which groups would be removed, the new description and the target OU.

    .EXAMPLE
        Import-Csv .\leavers.csv | Disable-AdLifecycleUser -ConfigPath .\lifecycle.config.psd1 -ExportPath .\removed.csv -Confirm:$false

        Bulk leavers from a CSV with SamAccountName and Ticket columns.

    .OUTPUTS
        AdLifecycle.LeaverResult. Applied is $false when -WhatIf was used, the prompt was declined
        or the account was skipped because it was already offboarded (Skipped = $true).
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    [OutputType('AdLifecycle.LeaverResult')]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [Alias('SamAccountName')]
        [ValidateNotNullOrEmpty()]
        [string]$Identity,

        [Parameter(Mandatory, ValueFromPipelineByPropertyName)]
        [ValidatePattern('^[\w#./-]{1,64}$')]
        [string]$Ticket,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$ConfigPath,

        [ValidateNotNullOrEmpty()]
        [string]$ExportPath,

        [switch]$Force,

        [switch]$ResetPassword,

        [ValidateNotNullOrEmpty()]
        [string]$LogPath,

        [ValidateNotNullOrEmpty()]
        [string]$Server,

        [System.Management.Automation.PSCredential]
        [System.Management.Automation.Credential()]
        $Credential = [System.Management.Automation.PSCredential]::Empty
    )

    begin {
        Assert-AdModule
        $config = Get-AdLifecycleConfig -Path $ConfigPath
        $connection = Get-AdLifecycleConnection -Server $Server -Credential $Credential -DiscoverWritable
        $disabledOu = [string]$config.DisabledOU

        $now = Get-Date
        $invariant = [System.Globalization.CultureInfo]::InvariantCulture
        $today = $now.ToString('yyyy-MM-dd', $invariant)
        $recordedAt = $now.ToString('yyyy-MM-dd HH:mm:ss', $invariant)

        $operator = Get-AdLifecycleOperator
        $auditLog = Resolve-AdLifecycleLogPath -LogPath $LogPath -Config $config

        # The account running this command, and the -Credential account (resolved in AD once,
        # by UPN or sAMAccountName, and compared by SID), are never offboarded.
        $callerSids = @(@(Get-AdLifecycleCallerSid) + @(Resolve-AdLifecycleCredentialSid -Connection $connection) | Where-Object { $_ })
    }

    process {
        try {
            $user = Get-ADUser -Identity $Identity -Properties Description, PrimaryGroupID, MemberOf, adminCount, tokenGroups -ErrorAction Stop @connection
            if (-not $user -or -not $user.DistinguishedName) {
                throw 'No such user.'
            }
        } catch {
            Write-Error -Message ("User '{0}' was not found: {1}" -f $Identity, $_.Exception.Message) -Category ObjectNotFound -TargetObject $Identity
            return
        }
        $userDn = [string]$user.DistinguishedName

        # Safety guard, before anything else is read or planned: see Get-AdLifecycleProtectionIssue.
        $refusal = Get-AdLifecycleProtectionIssue -User $user -CallerSid $callerSids -Force:$Force
        if ($refusal) {
            $message = "Refusing to offboard '{0}': {1}. Nothing was changed." -f $user.SamAccountName, $refusal
            if ($auditLog -and -not $WhatIfPreference) {
                Write-AdLifecycleAuditLog -Path $auditLog -Command 'Disable-AdLifecycleUser' -Target ([string]$user.SamAccountName) `
                    -DistinguishedName $userDn -Ticket $Ticket -Applied $false -Refused $refusal -Errors $message -Connection $connection
            }
            Write-Error -Message $message -Category PermissionDenied -TargetObject $Identity
            return
        }

        $parentDn = $userDn -replace '^(?:[^,\\]|\\.)+,', ''
        $needsMove = $parentDn -ne $disabledOu

        try {
            $memberships = @(Get-AdLifecycleUserGroup -User $user -Connection $connection)
        } catch {
            Write-Error -Message ("Could not read the group memberships of '{0}'; nothing was changed: {1}" -f $userDn, $_.Exception.Message) -Category ReadError -TargetObject $Identity
            return
        }

        # The primary group cannot be removed (AD refuses) and Domain Users is kept on purpose.
        # Both are matched by RID so this also works when "Domain Users" is localized.
        $kept = @($memberships | Where-Object { $_.IsPrimary -or $_.IsDomainUsers })
        $toRemove = @($memberships | Where-Object { -not ($_.IsPrimary -or $_.IsDomainUsers) })

        # Already disabled and in DisabledOU: a previous run got that far. Leave the description,
        # date and ticket of that run alone. With no groups left, skip the account; with groups
        # left (a removal failed last time), only remove those.
        $resume = $user.Enabled -eq $false -and -not $needsMove
        if ($resume -and $toRemove.Count -eq 0) {
            Write-Warning ("'{0}' is already disabled and in '{1}'; skipped (description and groups left as they are)." -f $user.SamAccountName, $disabledOu)
            [pscustomobject]@{
                PSTypeName          = 'AdLifecycle.LeaverResult'
                SamAccountName      = $user.SamAccountName
                DistinguishedName   = $userDn
                Ticket              = $Ticket
                Description         = $user.Description
                PreviousDescription = $user.Description
                PreviousGroups      = @()
                KeptGroups          = @()
                RemovedGroups       = @()
                FailedGroups        = @()
                TargetOU            = $disabledOu
                ExportPath          = $null
                PasswordReset       = $false
                Skipped             = $true
                Applied             = $false
            }
            return
        }
        if ($resume) {
            Write-Warning ("'{0}' is already disabled and in '{1}' but still in {2} group(s); only removing those (description left as it is)." -f $user.SamAccountName, $disabledOu, $toRemove.Count)
        }

        $description = 'Disabled {0} by {1} - ticket {2}' -f $today, $operator, $Ticket
        if ($resume) {
            $description = $user.Description
        }

        $result = [pscustomobject]@{
            PSTypeName          = 'AdLifecycle.LeaverResult'
            SamAccountName      = $user.SamAccountName
            DistinguishedName   = $userDn
            Ticket              = $Ticket
            Description         = $description
            PreviousDescription = $user.Description
            PreviousGroups      = @($memberships | ForEach-Object { $_.Name })
            KeptGroups          = @($kept | ForEach-Object { $_.Name })
            RemovedGroups       = @($toRemove | ForEach-Object { $_.Name })
            FailedGroups        = @()
            TargetOU            = $disabledOu
            ExportPath          = $null
            PasswordReset       = $false
            Skipped             = $false
            Applied             = $false
        }

        $steps = [System.Collections.Generic.List[string]]::new()
        if ($resume) {
            $steps.Add('Already disabled; keep the description')
        } else {
            $steps.Add('Disable the account')
            if ($ResetPassword) {
                $steps.Add('reset the password to a random value that is not kept')
            }
            $steps.Add("set description '$description'")
        }
        if ($toRemove.Count -gt 0) {
            $steps.Add(('remove from {0} group(s): {1}' -f $toRemove.Count, ($result.RemovedGroups -join ', ')))
        } else {
            $steps.Add('no group memberships to remove')
        }
        if ($kept.Count -gt 0) {
            $steps.Add(('keep {0}' -f ($result.KeptGroups -join ', ')))
        }
        if ($needsMove) {
            $steps.Add("move to '$disabledOu'")
        } else {
            $steps.Add("already in '$disabledOu'")
        }

        $target = '{0} ({1})' -f $user.SamAccountName, $userDn
        if (-not $PSCmdlet.ShouldProcess($target, ($steps -join '; '))) {
            $result
            return
        }

        if ($ExportPath) {
            $rows = foreach ($group in $memberships) {
                [pscustomobject]@{
                    SamAccountName         = $user.SamAccountName
                    UserDistinguishedName  = $userDn
                    GroupName              = $group.Name
                    GroupDistinguishedName = $group.DistinguishedName
                    Kept                   = [bool]($group.IsPrimary -or $group.IsDomainUsers)
                    Ticket                 = $Ticket
                    Operator               = $operator
                    RecordedAt             = $recordedAt
                }
            }
            try {
                $rows | Export-Csv -LiteralPath $ExportPath -NoTypeInformation -Encoding UTF8 -Append -Confirm:$false -ErrorAction Stop
            } catch {
                Write-Error -Message ("Could not write the membership record to '{0}'; '{1}' was not changed: {2}" -f $ExportPath, $user.SamAccountName, $_.Exception.Message) -Category WriteError -TargetObject $ExportPath
                return
            }
            $result.ExportPath = $ExportPath
        }

        # Everything below changes AD; the finally block writes the audit log line even when a
        # caller's -ErrorAction Stop turns one of the errors into a terminating one.
        $errors = [System.Collections.Generic.List[string]]::new()
        $removed = [System.Collections.Generic.List[string]]::new()
        $failed = [System.Collections.Generic.List[string]]::new()
        try {
            if (-not $resume) {
                try {
                    Disable-ADAccount -Identity $userDn -Confirm:$false -ErrorAction Stop @connection
                } catch {
                    $message = "Failed to disable '{0}'; no other changes were made: {1}" -f $userDn, $_.Exception.Message
                    $errors.Add($message)
                    Write-Error -Message $message -Category WriteError -TargetObject $Identity
                    return
                }
            }
            $result.Applied = $true

            if ($ResetPassword -and -not $resume) {
                # A new random password that nobody sees: generated, set, and dropped. It is not
                # returned, printed or logged. Old credentials cached anywhere stop working.
                $newPassword = $null
                try {
                    $newPassword = New-AdInitialPassword -Length 64
                    Set-ADAccountPassword -Identity $userDn -Reset -NewPassword $newPassword -Confirm:$false -ErrorAction Stop @connection
                    $result.PasswordReset = $true
                } catch {
                    $message = "'{0}' is disabled, but resetting its password failed: {1}" -f $userDn, $_.Exception.Message
                    $errors.Add($message)
                    Write-Error -Message $message -Category WriteError -TargetObject $Identity
                } finally {
                    if ($newPassword) {
                        $newPassword.Dispose()
                    }
                    $newPassword = $null
                }
            }

            if (-not $resume) {
                try {
                    Set-ADUser -Identity $userDn -Description $description -Confirm:$false -ErrorAction Stop @connection
                } catch {
                    $message = "'{0}' is disabled, but setting the description failed: {1}" -f $userDn, $_.Exception.Message
                    $errors.Add($message)
                    Write-Error -Message $message -Category WriteError -TargetObject $Identity
                }
            }

            foreach ($group in $toRemove) {
                try {
                    Remove-ADGroupMember -Identity $group.DistinguishedName -Members $userDn -Confirm:$false -ErrorAction Stop @connection
                    $removed.Add($group.Name)
                } catch {
                    $failed.Add($group.Name)
                    $message = "'{0}' is disabled, but removing it from group '{1}' failed: {2}" -f $userDn, $group.Name, $_.Exception.Message
                    $errors.Add($message)
                    Write-Error -Message $message -Category WriteError -TargetObject $group.Name
                }
            }
            $result.RemovedGroups = $removed.ToArray()
            $result.FailedGroups = $failed.ToArray()

            if ($needsMove) {
                try {
                    Move-ADObject -Identity $userDn -TargetPath $disabledOu -Confirm:$false -ErrorAction Stop @connection
                } catch {
                    $message = "'{0}' is disabled, but moving it to '{1}' failed: {2}" -f $userDn, $disabledOu, $_.Exception.Message
                    $errors.Add($message)
                    Write-Error -Message $message -Category WriteError -TargetObject $Identity
                }
            }

            $result
        } finally {
            if ($auditLog) {
                $moveTo = $null
                if ($needsMove) {
                    $moveTo = $disabledOu
                }
                $newDescription = $description
                if ($resume) {
                    $newDescription = $null
                }
                $changes = [ordered]@{
                    Disable       = -not $resume
                    ResetPassword = [bool]$ResetPassword -and -not $resume
                    Description   = $newDescription
                    RemoveGroups  = @($toRemove | ForEach-Object { $_.Name })
                    KeptGroups    = @($kept | ForEach-Object { $_.Name })
                    MoveTo        = $moveTo
                    ExportPath    = $result.ExportPath
                }
                Write-AdLifecycleAuditLog -Path $auditLog -Command 'Disable-AdLifecycleUser' -Target ([string]$user.SamAccountName) `
                    -DistinguishedName $userDn -Ticket $Ticket -Changes $changes -Applied $result.Applied `
                    -FailedGroups $failed.ToArray() -Errors $errors.ToArray() -Connection $connection
            }
        }
    }
}
