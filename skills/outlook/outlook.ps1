<#
outlook.ps1 - read and write the Outlook calendar and mail through the classic
Outlook COM object model. Windows PowerShell 5.1 or later; classic Outlook
must be installed (the new Outlook app has no COM interface).

Usage: outlook.ps1 <command> [-Name value ...]   (see SKILL.md)

Output: JSON on stdout; on failure {"success":false,"error":"..."} on stderr.
Exit codes: 0 ok, 1 general, 2 Outlook unavailable, 3 validation.

Keep this file ASCII-only: Windows PowerShell 5.1 reads BOM-less scripts in
the ANSI code page.
#>
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false
$script:Warnings = New-Object System.Collections.ArrayList
$script:Started = $false

# ---------------------------------------------------------------- helpers

function Die([int]$Code, [string]$Message) {
  $e = New-Object System.Exception $Message
  $e.Data['exit'] = $Code
  throw $e
}

function Warn([string]$Message) { [void]$script:Warnings.Add($Message) }

function Emit($Result) {
  $out = [ordered]@{ success = $true }
  foreach ($k in $Result.Keys) { $out[$k] = $Result[$k] }
  if ($script:Warnings.Count) { $out['warnings'] = @($script:Warnings.ToArray()) }
  [Console]::Out.WriteLine(($out | ConvertTo-Json -Depth 8 -Compress))
}

$DateFormats = [string[]]@('yyyy-MM-dd', 'yyyy-MM-ddTHH:mm', 'yyyy-MM-dd HH:mm',
  'yyyy-MM-ddTHH:mm:ss', 'yyyy-MM-dd HH:mm:ss')

function Parse-Date([string]$Value, [string]$Name) {
  $d = [datetime]::MinValue
  if ([datetime]::TryParseExact($Value, $DateFormats,
      [Globalization.CultureInfo]::InvariantCulture,
      [Globalization.DateTimeStyles]::None, [ref]$d)) { return $d }
  $o = [datetimeoffset]::MinValue
  if ([datetimeoffset]::TryParse($Value, [Globalization.CultureInfo]::InvariantCulture,
      [Globalization.DateTimeStyles]::None, [ref]$o)) { return $o.LocalDateTime }
  Die 3 "-$Name must be YYYY-MM-DD or YYYY-MM-DDTHH:MM (got '$Value')"
}

function Has-Time([string]$Value) { return $Value -match '\d[T ]\d' }

function Fmt($d) {
  if ($null -eq $d) { return $null }
  $d = [datetime]$d
  if ($d.Year -ge 4500) { return $null }   # Outlook's "none" date
  return $d.ToString('yyyy-MM-ddTHH:mm:sszzz')
}

# Jet filters take dates in the local short format.
function Jet-Date([datetime]$d) { return "'" + $d.ToString('g') + "'" }

function Dasl-Quote([string]$s) { return $s.Replace("'", "''") }

function Split-List([string]$s) {
  if (-not $s) { return @() }
  return @($s -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function Read-Body {
  if ($BodyStdin) {
    if ($BodyFile) { Die 3 'Use either -BodyFile or -BodyStdin' }
    [Console]::InputEncoding = New-Object System.Text.UTF8Encoding $false
    return [Console]::In.ReadToEnd()
  }
  if (-not $BodyFile) { return $null }
  if (-not (Test-Path -LiteralPath $BodyFile -PathType Leaf)) { Die 3 "-BodyFile not found: $BodyFile" }
  return [IO.File]::ReadAllText($BodyFile, [Text.Encoding]::UTF8)
}

function Html-Escape([string]$s) {
  $s = [Net.WebUtility]::HtmlEncode($s)
  return ($s -replace "`r?`n", '<br>')
}

function Need([string]$Value, [string]$Name) {
  if (-not $Value) { Die 3 "$Command requires -$Name" }
}

$ShowAsMap = @{ free = 0; tentative = 1; busy = 2; oof = 3; workingelsewhere = 4 }
$ShowAsName = @('free', 'tentative', 'busy', 'oof', 'workingElsewhere')
$ResponseName = @('none', 'organizer', 'tentative', 'accepted', 'declined', 'notResponded')
$AttendeeType = @{ 0 = 'organizer'; 1 = 'required'; 2 = 'optional'; 3 = 'resource' }

# ---------------------------------------------------------------- Outlook session

$PrefKey = 'HKCU:\Software\Microsoft\Office\16.0\Outlook\Preferences'
$ConnectTimeout = 45

function Connect-Outlook {
  $running = [bool](Get-Process OUTLOOK -ErrorAction SilentlyContinue)
  $flip = $false
  if (-not $running) {
    $p = Get-ItemProperty $PrefKey -Name UseNewOutlook -ErrorAction SilentlyContinue
    if ($p -and $p.UseNewOutlook -eq 1) { $flip = $true }
  }
  # The new Outlook toggle makes COM activation fail; flip it only for the
  # instant the classic process is created, and always put it back.
  try {
    if ($flip) { Set-ItemProperty $PrefKey -Name UseNewOutlook -Value 0 }
    $app = New-Object -ComObject Outlook.Application
  } catch {
    Die 2 ("Cannot start classic Outlook over COM: " + $_.Exception.Message +
      " Classic Outlook (not only the new Outlook app) must be installed and set up with a profile.")
  } finally {
    if ($flip) { Set-ItemProperty $PrefKey -Name UseNewOutlook -Value 1 }
  }
  $script:Started = -not $running
  $script:Flipped = $flip
  return $app
}

$SyncSource = @'
using System;
using System.Threading;
using Ol = Microsoft.Office.Interop.Outlook;
public static class CyberianOutlookSync {
  public static string Run(object ns, int timeoutMs) {
    var so = ((Ol.NameSpace)ns).SyncObjects[1];
    var done = new ManualResetEvent(false);
    string err = null;
    Ol.SyncObjectEvents_SyncEndEventHandler onEnd = () => done.Set();
    Ol.SyncObjectEvents_OnErrorEventHandler onErr = (code, desc) => { err = desc; };
    var ev = (Ol.SyncObjectEvents_Event)so;
    ev.SyncEnd += onEnd;
    ev.OnError += onErr;
    try {
      so.Start();
      if (!done.WaitOne(timeoutMs)) return "timeout";
      return err == null ? "ok" : err;
    } finally {
      ev.SyncEnd -= onEnd;
      ev.OnError -= onErr;
    }
  }
}
'@

# Run Send/Receive for all accounts and wait for it to finish. A freshly
# started classic Outlook otherwise serves whatever its cache held when it
# last ran, and queued mail may not leave before the process exits.
function Sync-Outlook($ns, [string]$Why, [bool]$Strict = $false) {
  # A cold-started classic Outlook reports olCachedDisconnected (400) for a few
  # seconds; Send/Receive started then ends at once without syncing anything.
  # Wait until it is connected (500-800) or has no Exchange account (0).
  $mode = -1
  $deadline = (Get-Date).AddSeconds($ConnectTimeout)
  while ($true) {
    try { $mode = [int]$ns.ExchangeConnectionMode } catch { $mode = -1 }
    if ($mode -eq 0 -or $mode -ge 500) { break }
    if ((Get-Date) -gt $deadline) {
      $msg = "Classic Outlook did not connect to the server within $ConnectTimeout s (connection mode $mode)"
      if ($Strict) { Die 2 ($msg + '; its cache may be stale, so nothing was read. Retry later, or pass -NoSync to read the cache anyway.') }
      Warn "$msg; Send/Receive ($Why) skipped"
      return
    }
    Start-Sleep -Milliseconds 500
  }
  try {
    if (-not ('CyberianOutlookSync' -as [type])) {
      $pia = [Reflection.Assembly]::LoadWithPartialName('Microsoft.Office.Interop.Outlook')
      if (-not $pia) { throw 'Outlook interop assembly not found' }
      Add-Type -ReferencedAssemblies $pia.Location -TypeDefinition $SyncSource
    }
    $r = [CyberianOutlookSync]::Run($ns, 60000)
    if ($r -ne 'ok') { Warn "Send/Receive ($Why) did not finish cleanly: $r" }
  } catch {
    Warn "Send/Receive ($Why) could not be awaited: $($_.Exception.Message)"
  }
}

# Classic Outlook submits whatever waits in its Outbox as soon as it connects
# to the server, before this script can act. Report it so the user knows
# which messages went out and why.
function Check-Outbox($ns, [int]$FolderId = 4) {
  try {
    $items = @($ns.GetDefaultFolder($FolderId).Items | ForEach-Object { $_ })
  } catch { return }
  if (-not $items.Count) { return }
  $list = @($items | ForEach-Object {
    $to = ''; try { $to = [string]$_.To } catch { }
    "'" + [string]$_.Subject + "'" + $(if ($to) { " to $to" } else { '' })
  })
  Warn ("Classic Outlook's Outbox held $($items.Count) message(s) already queued for sending: " + ($list -join '; ') +
    ". These were queued earlier in classic Outlook (the user clicked Send there before). Classic Outlook sends its " +
    "Outbox by itself whenever it starts and connects to the server; this tool did not create or send them and cannot hold them back. " +
    "Drafts are never sent this way.")
}

function Get-Smtp($entry) {
  if ($null -eq $entry) { return $null }
  if ($entry.Type -ne 'EX') { return [string]$entry.Address }
  # Exchange entries: mailbox user, distribution list, then PR_SMTP_ADDRESS.
  # Entries without any SMTP address (disabled accounts) give null, not the DN.
  $candidates = @(
    { $entry.GetExchangeUser().PrimarySmtpAddress },
    { $entry.GetExchangeDistributionList().PrimarySmtpAddress },
    { $entry.PropertyAccessor.GetProperty('http://schemas.microsoft.com/mapi/proptag/0x39FE001F') })
  foreach ($c in $candidates) {
    try { $v = [string](& $c); if ($v) { return $v } } catch { }
  }
  return $null
}

function Get-SenderSmtp($m) {
  try {
    if ($m.SenderEmailType -ne 'EX') { return $m.SenderEmailAddress }
    try { return $m.PropertyAccessor.GetProperty('http://schemas.microsoft.com/mapi/proptag/0x5D01001F') } catch { }
    return Get-Smtp $m.Sender
  } catch { return $null }
}

function Recipient-List($recipients, [bool]$Meeting) {
  $list = New-Object System.Collections.ArrayList
  foreach ($r in $recipients) {
    $o = [ordered]@{ name = [string]$r.Name; email = (Get-Smtp $r.AddressEntry) }
    if ($Meeting) {
      $o['type'] = $AttendeeType[[int]$r.Type]
      $o['response'] = $ResponseName[[int]$r.MeetingResponseStatus]
    } else {
      $o['type'] = @{ 1 = 'to'; 2 = 'cc'; 3 = 'bcc' }[[int]$r.Type]
    }
    [void]$list.Add($o)
  }
  return , @($list.ToArray())
}

function Resolve-Or-Die($item) {
  if ($item.Recipients.Count -eq 0) { return }
  if (-not $item.Recipients.ResolveAll()) {
    $bad = @($item.Recipients | Where-Object { -not $_.Resolved } | ForEach-Object { $_.Name })
    Die 3 ("Cannot resolve recipient(s): " + ($bad -join '; '))
  }
}

function Add-Recipients($item, [string]$List, [int]$Type) {
  foreach ($a in (Split-List $List)) { $r = $item.Recipients.Add($a); $r.Type = $Type }
}

function Add-Attachments($item) {
  foreach ($p in (Split-List $Attach)) {
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { Die 3 "-Attach file not found: $p" }
    [void]$item.Attachments.Add((Resolve-Path -LiteralPath $p).ProviderPath)
  }
}

# ---------------------------------------------------------------- calendar

function Is-Meeting($a) { return ([int]$a.MeetingStatus -ne 0) }
function Is-Organizer($a) { return ([int]$a.MeetingStatus -eq 1 -or [int]$a.ResponseStatus -eq 1) }
function Has-Attendees($a) {
  foreach ($r in $a.Recipients) { if ([int]$r.MeetingResponseStatus -ne 1) { return $true } }
  return $false
}

function Meeting-Url($a) {
  foreach ($t in @([string]$a.Body, [string]$a.Location)) {
    $m = [regex]::Match($t, 'https://teams\.microsoft\.com/l/meetup-join/[^\s<>"]+')
    if ($m.Success) { return $m.Value }
  }
  return $null
}

function Event-Record($a, [string]$Level) {
  $r = [ordered]@{
    id         = [string]$a.EntryID
    subject    = [string]$a.Subject
    start      = Fmt $a.Start
    end        = Fmt $a.End
    allDay     = [bool]$a.AllDayEvent
    location   = [string]$a.Location
    organizer  = [string]$a.Organizer
    showAs     = $ShowAsName[[int]$a.BusyStatus]
    isMeeting  = (Is-Meeting $a)
    isOrganizer = (Is-Meeting $a) -and (Is-Organizer $a)
    myResponse = $ResponseName[[int]$a.ResponseStatus]
    cancelled  = @(5, 7) -contains [int]$a.MeetingStatus
    recurring  = [bool]$a.IsRecurring
    categories = [string]$a.Categories
  }
  if ($a.IsRecurring) { $r['occurrence'] = Fmt $a.Start }
  if ($Level -eq 'none') { return $r }
  $r['reminderMinutes'] = if ($a.ReminderSet) { [int]$a.ReminderMinutesBeforeStart } else { $null }
  $r['meetingUrl'] = Meeting-Url $a
  $r['attendees'] = Recipient-List $a.Recipients $true
  $body = [string]$a.Body
  if ($Level -eq 'preview' -and $body.Length -gt 300) { $body = $body.Substring(0, 300) + '...' }
  $r['body'] = $body
  return $r
}

function Day-Range {
  # Dates are inclusive days; a value with a time is an exact bound.
  $s = if ($Start) { Parse-Date $Start 'Start' } else { (Get-Date).Date }
  $e = $s.Date.AddDays(1)
  if ($End) {
    $e = Parse-Date $End 'End'
    if (-not (Has-Time $End)) { $e = $e.Date.AddDays(1) }
  }
  if ($e -le $s) { Die 3 '-End must be after -Start' }
  return @($s, $e)
}

function Find-Events($ns, [datetime]$s, [datetime]$e) {
  $items = $ns.GetDefaultFolder(9).Items
  $items.Sort('[Start]')
  $items.IncludeRecurrences = $true
  $f = '[Start] < ' + (Jet-Date $e) + ' AND [End] > ' + (Jet-Date $s)
  $list = New-Object System.Collections.ArrayList
  $n = 0
  foreach ($a in $items.Restrict($f)) {
    if (++$n -gt 5000) { Warn 'Stopped after 5000 items'; break }
    if ($a.Start -ge $e) { break }
    if ($a.End -le $s -and $a.Start -lt $s) { continue }
    [void]$list.Add($a)
  }
  return , $list
}

# Resolve -Id (and -Occurrence for one instance of a series).
function Get-Event($ns) {
  Need $Id 'Id'
  try { $a = $ns.GetItemFromID($Id) } catch { Die 3 "No item with -Id $Id" }
  if ([int]$a.Class -ne 26) { Die 3 "-Id is not a calendar item" }
  if ($a.Parent.EntryID -eq $ns.GetDefaultFolder(3).EntryID) { Die 3 'This item is in Deleted Items' }
  if ($Occurrence) {
    if ($Series) { Die 3 'Use either -Occurrence or -Series' }
    if (-not $a.IsRecurring) { Die 3 '-Occurrence given but the item is not recurring' }
    $when = Parse-Date $Occurrence 'Occurrence'
    # The pattern's Parent is the series master, whichever instance -Id names.
    try { return $a.GetRecurrencePattern().GetOccurrence($when) } catch { }
    foreach ($o in (Find-Events $ns $when.Date $when.Date.AddDays(1))) {
      if ($o.GlobalAppointmentID -eq $a.GlobalAppointmentID -and $o.Start -eq $when) { return $o }
    }
    Die 3 "No occurrence of this series starts at $Occurrence"
  }
  return $a
}

function Require-Scope($a, [string]$Action) {
  if ($a.IsRecurring -and [int]$a.RecurrenceState -eq 1 -and -not $Series) {
    Die 3 "This is a recurring series: pass -Occurrence <start> to $Action one instance, or -Series for the whole series"
  }
}

function Apply-EventFields($a) {
  if ($Subject) { $a.Subject = $Subject }
  if ($Location) { $a.Location = $Location }
  if ($ShowAs) {
    $k = $ShowAs.ToLower()
    if (-not $ShowAsMap.ContainsKey($k)) { Die 3 '-ShowAs must be free, tentative, busy, oof or workingElsewhere' }
    $a.BusyStatus = $ShowAsMap[$k]
  }
  if ($Reminder) {
    if ($Reminder -eq 'none') { $a.ReminderSet = $false }
    elseif ($Reminder -match '^\d+$') { $a.ReminderSet = $true; $a.ReminderMinutesBeforeStart = [int]$Reminder }
    else { Die 3 '-Reminder must be minutes or none' }
  }
  if ($CategoriesGiven) { $a.Categories = $Categories }
}

function Apply-EventTimes($a, [bool]$IsNew) {
  if (-not $Start -and -not $End) { return }
  if ($AllDay) {
    $s = if ($Start) { (Parse-Date $Start 'Start').Date } else { ([datetime]$a.Start).Date }
    $e = if ($End) { (Parse-Date $End 'End').Date.AddDays(1) } else { $s.AddDays(1) }
    $a.AllDayEvent = $true
    $a.Start = $s; $a.End = $e
    return
  }
  $dur = if ($IsNew) { [timespan]::FromMinutes(30) } else { ([datetime]$a.End) - ([datetime]$a.Start) }
  $s = if ($Start) { Parse-Date $Start 'Start' } else { [datetime]$a.Start }
  $e = if ($End) { Parse-Date $End 'End' } else { $s + $dur }
  if ($e -le $s) { Die 3 '-End must be after -Start' }
  $a.AllDayEvent = $false
  $a.Start = $s; $a.End = $e
}

function Apply-Repeat($a) {
  if (-not $Repeat) {
    if ($RepeatUntil -or $RepeatCount) { Die 3 '-RepeatUntil and -RepeatCount need -Repeat' }
    return
  }
  $kind = $Repeat.ToLower()
  if (@('daily', 'weekdays', 'weekly', 'monthly') -notcontains $kind) { Die 3 '-Repeat must be daily, weekdays, weekly or monthly' }
  if ($RepeatUntil -and $RepeatCount) { Die 3 'Use either -RepeatUntil or -RepeatCount' }
  $s = [datetime]$a.Start; $e = [datetime]$a.End; $allDay = [bool]$a.AllDayEvent
  $p = $a.GetRecurrencePattern()
  switch ($kind) {
    'daily'    { $p.RecurrenceType = 0 }
    'weekdays' { $p.RecurrenceType = 1; $p.DayOfWeekMask = 62 }
    'weekly'   { $p.RecurrenceType = 1; $p.DayOfWeekMask = [int][Math]::Pow(2, [int]$s.DayOfWeek) }
    'monthly'  { $p.RecurrenceType = 2; $p.DayOfMonth = $s.Day }
  }
  $p.PatternStartDate = $s.Date
  if (-not $allDay) { $p.StartTime = $s; $p.EndTime = $e }
  if ($RepeatUntil) {
    $u = (Parse-Date $RepeatUntil 'RepeatUntil').Date
    if ($u -lt $s.Date) { Die 3 '-RepeatUntil is before -Start' }
    $p.PatternEndDate = $u
  } elseif ($RepeatCount) {
    $n = 0
    if (-not [int]::TryParse($RepeatCount, [ref]$n) -or $n -lt 1) { Die 3 '-RepeatCount must be a positive number' }
    $p.Occurrences = $n
  } else {
    Die 3 'A repeating item needs -RepeatUntil or -RepeatCount'
  }
}

function Insert-DisplayedBody($item, [string]$Text) {
  # The Teams add-in rewrites the body when the window opens, so text set
  # earlier is lost; insert into this item's open editor instead.
  try { $item.GetInspector.WordEditor.Range(0, 0).InsertBefore($Text + "`r`n") }
  catch { Warn "Could not insert the body into the open window: $($_.Exception.Message)" }
}

function Cmd-Events($ns) {
  $s, $e = Day-Range
  $level = if ($Details) { 'preview' } else { 'none' }
  $out = New-Object System.Collections.ArrayList
  foreach ($a in (Find-Events $ns $s $e)) {
    if (-not $IncludeCancelled -and @(5, 7) -contains [int]$a.MeetingStatus) { continue }
    [void]$out.Add((Event-Record $a $level))
  }
  Emit ([ordered]@{ start = Fmt $s; end = Fmt $e; count = $out.Count; events = @($out.ToArray()) })
}

function Cmd-Event($ns) {
  $a = Get-Event $ns
  Emit ([ordered]@{ event = (Event-Record $a 'full') })
}

function Cmd-EventCreate($app, $ns) {
  Need $Subject 'Subject'; Need $Start 'Start'
  $a = $app.CreateItem(1)
  $a.Subject = $Subject
  Apply-EventTimes $a $true
  Apply-Repeat $a
  Apply-EventFields $a
  $body = Read-Body
  Add-Recipients $a $Required 1
  Add-Recipients $a $Optional 2
  $invite = $a.Recipients.Count -gt 0
  if ($invite) {
    if (-not ($Send -or $Display)) { Die 3 'Attendees given: pass -Send to send the invitation, or -Display to review it in Outlook' }
    $a.MeetingStatus = 1
    Resolve-Or-Die $a
  }
  if ($Display) {
    $a.Display()
    if ($body) { Insert-DisplayedBody $a $body }
    Emit ([ordered]@{ action = 'displayed'; event = (Event-Record $a 'none') })
    return
  }
  if ($body) { $a.Body = $body }
  if ($invite) { $a.Send(); $action = 'sent' } else { $a.Save(); $action = 'saved' }
  if ($invite -and $script:Started) { Sync-Outlook $ns 'after send' }
  Emit ([ordered]@{ action = $action; event = (Event-Record $a 'none') })
}

function Cmd-EventUpdate($app, $ns) {
  # Outlook stores a single occurrence's subject and location in the series'
  # recurrence blob in the ANSI code page; some non-ASCII values there corrupt
  # the whole series (it can no longer be opened or deleted). Times, body,
  # show-as and reminder are stored elsewhere and are safe.
  $a = Get-Event $ns
  Require-Scope $a 'update'
  if ($a.IsRecurring -and [int]$a.RecurrenceState -ne 1) {
    foreach ($pair in @(@('Subject', $Subject), @('Location', $Location))) {
      if ($pair[1] -and $pair[1] -match '[^\x00-\x7F]') {
        Die 3 ("-$($pair[0]) with non-ASCII text cannot be set on a single occurrence: Outlook can corrupt the whole series. " +
          'Change it on the whole series (-Series), or ask the user to edit that occurrence in Outlook.')
      }
    }
  }
  if ((Is-Meeting $a) -and -not (Is-Organizer $a)) {
    Die 3 'You are not the organizer of this meeting; use event-respond instead'
  }
  $hadAttendees = Has-Attendees $a
  Apply-EventTimes $a $false
  Apply-EventFields $a
  $body = Read-Body
  if ($null -ne $body) { $a.Body = $body }
  Add-Recipients $a $Required 1
  Add-Recipients $a $Optional 2
  foreach ($x in (Split-List $RemoveAttendees)) {
    $hit = $false
    for ($i = $a.Recipients.Count; $i -ge 1; $i--) {
      $r = $a.Recipients.Item($i)
      if ($r.Name -like "*$x*" -or (Get-Smtp $r.AddressEntry) -like "*$x*") { $r.Delete(); $hit = $true }
    }
    if (-not $hit) { Die 3 "-RemoveAttendees: no attendee matches '$x'" }
  }
  if ($hadAttendees -and -not (Has-Attendees $a)) {
    Die 3 'That would remove every attendee; cancel the meeting with event-delete -Send instead'
  }
  if (Has-Attendees $a) {
    if (-not ($Send -or $Display)) { Die 3 'This meeting has attendees: pass -Send to send the update, or -Display to review it in Outlook' }
    if ($a.MeetingStatus -eq 0) { $a.MeetingStatus = 1 }
    Resolve-Or-Die $a
    if ($Display) { $a.Display(); $action = 'displayed' }
    else { $a.Send(); $action = 'sent'; if ($script:Started) { Sync-Outlook $ns 'after send' } }
  } else {
    $a.Save(); $action = 'saved'
  }
  Emit ([ordered]@{ action = $action; event = (Event-Record $a 'none') })
}

function Cmd-EventDelete($ns) {
  $a = Get-Event $ns
  Require-Scope $a 'delete'
  $rec = Event-Record $a 'none'
  if ((Is-Meeting $a) -and -not (Is-Organizer $a)) {
    Die 3 'You are not the organizer of this meeting; use event-respond -Response decline instead'
  }
  if ((Is-Meeting $a) -and (Has-Attendees $a)) {
    if (-not $Send) { Die 3 'This meeting has attendees: pass -Send to send the cancellation' }
    $a.MeetingStatus = 5
    $a.Send()
    $a.Delete()
    $action = 'cancelled'
    if ($script:Started) { Sync-Outlook $ns 'after send' }
  } else {
    $a.Delete(); $action = 'deleted'
  }
  Emit ([ordered]@{ action = $action; event = $rec })
}

function Cmd-EventRespond($ns) {
  $a = Get-Event $ns
  Require-Scope $a 'respond to'
  $codes = @{ accept = 3; tentative = 2; decline = 4 }
  $k = ([string]$Response).ToLower()
  if (-not $codes.ContainsKey($k)) { Die 3 '-Response must be accept, tentative or decline' }
  if (-not (Is-Meeting $a) -or (Is-Organizer $a)) { Die 3 'Only meetings organized by someone else can be responded to' }
  # Responding always notifies the organizer (when they asked for responses),
  # so there is no calendar-only mode.
  if (-not $Send) { Die 3 'Pass -Send to send the response to the organizer' }
  $rec = Event-Record $a 'none'
  $body = Read-Body
  $reply = $a.Respond($codes[$k], $true, $false)
  if ($null -eq $reply) {
    Warn 'Outlook created no response message (the organizer may not have requested responses); your calendar was updated'
    $action = 'updated'
  } else {
    if ($body) { $reply.Body = $body }
    $reply.Send()
    if ($script:Started) { Sync-Outlook $ns 'after send' }
    $action = 'sent'
  }
  $rec['myResponse'] = @{ accept = 'accepted'; tentative = 'tentative'; decline = 'declined' }[$k]
  Emit ([ordered]@{ action = $action; event = $rec })
}

# ---------------------------------------------------------------- mail

$FolderIds = @{ inbox = 6; sent = 5; drafts = 16; deleted = 3; outbox = 4; junk = 23; calendar = 9 }

function Get-Folder($ns, [string]$Path) {
  $parts = @($Path -split '[/\\]' | Where-Object { $_ })
  if (-not $parts) { Die 3 '-Folder is empty' }
  $first = $parts[0].ToLower()
  if ($FolderIds.ContainsKey($first)) { $f = $ns.GetDefaultFolder($FolderIds[$first]) }
  else {
    try { $f = $ns.DefaultStore.GetRootFolder().Folders.Item($parts[0]) }
    catch { Die 3 "Folder not found: $($parts[0])" }
  }
  for ($i = 1; $i -lt $parts.Count; $i++) {
    try { $f = $f.Folders.Item($parts[$i]) } catch { Die 3 "Folder not found: $($parts[$i]) under $($f.FolderPath)" }
  }
  return $f
}

# PR_INTERNET_MESSAGE_ID: stable across folder moves, unlike EntryID.
$PropMessageId = 'http://schemas.microsoft.com/mapi/proptag/0x1035001F'

function Mail-Record($m) {
  $r = [ordered]@{
    id       = [string]$m.EntryID
    kind     = [string]$m.MessageClass
    received = $null
    from     = $null
    fromEmail = $null
    to       = $null
    subject  = [string]$m.Subject
    unread   = $null
    attachments = 0
  }
  try { $r['received'] = Fmt $m.ReceivedTime } catch { }
  try { $r['from'] = [string]$m.SenderName; $r['fromEmail'] = Get-SenderSmtp $m } catch { }
  try { $r['to'] = [string]$m.To } catch { }
  try { $r['unread'] = [bool]$m.UnRead } catch { }
  try { $r['attachments'] = [int]$m.Attachments.Count } catch { }
  try { $r['categories'] = @(Split-Categories $m.Categories) } catch { $r['categories'] = @() }
  try { $r['flag'] = @{ 0 = 'none'; 1 = 'complete'; 2 = 'flagged' }[[int]$m.FlagStatus] } catch { $r['flag'] = $null }
  try { $r['importance'] = @('low', 'normal', 'high')[[int]$m.Importance] } catch { }
  try { $r['conversation'] = [string]$m.ConversationTopic } catch { }
  $r['messageId'] = $null
  try { $r['messageId'] = [string]$m.PropertyAccessor.GetProperty($PropMessageId) } catch { }
  if (-not $r['messageId']) { $r['messageId'] = $null }
  return $r
}

# Outlook joins categories with the locale's list separator.
function Split-Categories($Value) {
  if (-not $Value) { return @() }
  return @(([string]$Value) -split '\s*[,;]\s*' | Where-Object { $_ })
}

function Cmd-MailList($ns) {
  $n = 0
  if (-not [int]::TryParse($Top, [ref]$n) -or $n -lt 1) { Die 3 '-Top must be a positive number' }
  $f = Get-Folder $ns $Folder
  $items = $f.Items
  $items.Sort('[ReceivedTime]', $true)
  $jet = New-Object System.Collections.ArrayList
  if ($Since) { [void]$jet.Add('[ReceivedTime] >= ' + (Jet-Date (Parse-Date $Since 'Since'))) }
  if ($Until) {
    $u = Parse-Date $Until 'Until'
    if (-not (Has-Time $Until)) { $u = $u.Date.AddDays(1) }
    [void]$jet.Add('[ReceivedTime] < ' + (Jet-Date $u))
  }
  if ($Unread) { [void]$jet.Add('[UnRead] = True') }
  if ($jet.Count) { $items = $items.Restrict(($jet.ToArray() -join ' AND ')) }
  $dasl = New-Object System.Collections.ArrayList
  if ($From) {
    $q = Dasl-Quote $From
    [void]$dasl.Add("(""urn:schemas:httpmail:fromname"" LIKE '%$q%' OR ""urn:schemas:httpmail:fromemail"" LIKE '%$q%')")
  }
  if ($Query) {
    $q = Dasl-Quote $Query
    [void]$dasl.Add("(""urn:schemas:httpmail:subject"" LIKE '%$q%' OR ""urn:schemas:httpmail:textdescription"" LIKE '%$q%')")
  }
  foreach ($c in (Split-List $Category)) {
    [void]$dasl.Add('"urn:schemas-microsoft-com:office:office#Keywords"' + " = '" + (Dasl-Quote $c) + "'")
  }
  # PR_FLAG_STATUS in a restriction can lag behind a flag set moments ago;
  # PR_TODO_ITEM_FLAGS does not. Narrow with either, then check each item.
  if ($Flagged) {
    [void]$dasl.Add('("http://schemas.microsoft.com/mapi/proptag/0x10900003" = 2 OR "http://schemas.microsoft.com/mapi/proptag/0x0E2B0003" = 1)')
  }
  if ($dasl.Count) { $items = $items.Restrict('@SQL=' + ($dasl.ToArray() -join ' AND ')) }
  $exclude = @(Split-List $ExcludeCategory)
  $out = New-Object System.Collections.ArrayList
  foreach ($m in $items) {
    if ($Flagged) { try { if ([int]$m.FlagStatus -ne 2) { continue } } catch { continue } }
    if ($exclude.Count) {
      $mine = @(Split-Categories $m.Categories)
      if (@($exclude | Where-Object { $mine -contains $_ }).Count) { continue }
    }
    [void]$out.Add((Mail-Record $m))
    if ($out.Count -ge $n) { break }
  }
  Emit ([ordered]@{ folder = [string]$f.FolderPath; count = $out.Count; messages = @($out.ToArray()) })
}

function Get-Mail($ns) {
  if ($MessageId) {
    if ($Id) { Die 3 'Use either -Id or -MessageId' }
    $f = Get-Folder $ns $Folder
    $hit = $f.Items.Restrict('@SQL="' + $PropMessageId + '"' + " = '" + (Dasl-Quote $MessageId) + "'")
    foreach ($m in $hit) { return $m }
    Die 3 "No message with -MessageId $MessageId in $($f.FolderPath) (pass -Folder if it was moved)"
  }
  Need $Id 'Id'
  try { $m = $ns.GetItemFromID($Id) } catch { Die 3 "No item with -Id $Id" }
  if ([int]$m.Class -eq 26) { Die 3 '-Id is a calendar item; use the event commands' }
  return $m
}

$SaveFormats = @{ msg = 9; mht = 10; html = 5; txt = 0 }

function Safe-Name([string]$s) {
  foreach ($c in [IO.Path]::GetInvalidFileNameChars()) { $s = $s.Replace([string]$c, '_') }
  $s = ($s -replace '\s+', ' ').Trim().TrimEnd('.')
  if ($s.Length -gt 120) { $s = $s.Substring(0, 120) }
  if (-not $s) { $s = 'message' }
  return $s
}

function Cmd-MailSave($ns) {
  Need $SaveTo 'SaveTo'
  $fmt = if ($Format) { $Format.ToLower() } else { 'msg' }
  if (-not $SaveFormats.ContainsKey($fmt)) { Die 3 '-Format must be msg, mht, html or txt' }
  $m = Get-Mail $ns
  if (Test-Path -LiteralPath $SaveTo -PathType Container) {
    $stamp = ''
    try { $stamp = ([datetime]$m.ReceivedTime).ToString('yyyyMMdd-HHmm') + ' ' } catch { }
    $dir = (Resolve-Path -LiteralPath $SaveTo).ProviderPath
    $target = Join-Path $dir ($stamp + (Safe-Name ([string]$m.Subject)) + '.' + $fmt)
  } else {
    $parent = Split-Path -Parent $SaveTo
    if ($parent -and -not (Test-Path -LiteralPath $parent -PathType Container)) { Die 3 "-SaveTo folder not found: $parent" }
    $target = $SaveTo
  }
  if (Test-Path -LiteralPath $target) { Die 3 "File already exists: $target" }
  # Outlook cannot write .msg (structured storage) to some locations such as
  # \\wsl.localhost shares, so save locally first and move the file there.
  $tmp = Join-Path ([IO.Path]::GetTempPath()) ('cyberian-outlook-' + [guid]::NewGuid().ToString('N') + '.' + $fmt)
  try {
    $m.SaveAs($tmp, $SaveFormats[$fmt])
    Move-Item -LiteralPath $tmp -Destination $target
  } finally {
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
  }
  Emit ([ordered]@{ saved = $target; format = $fmt; message = (Mail-Record $m) })
}

function Cmd-MailMark($ns) {
  $add = @(Split-List $AddCategories)
  $remove = @(Split-List $RemoveCategories)
  $flagOps = @(@($Flag, $Unflag, $FlagComplete) | Where-Object { $_ }).Count
  if ($flagOps -gt 1) { Die 3 'Use only one of -Flag, -Unflag, -FlagComplete' }
  if ($MarkRead -and $MarkUnread) { Die 3 'Use either -MarkRead or -MarkUnread' }
  if (-not ($add.Count -or $remove.Count -or $flagOps -or $MarkRead -or $MarkUnread)) {
    Die 3 'Nothing to change: pass -AddCategories, -RemoveCategories, -Flag, -Unflag, -FlagComplete, -MarkRead or -MarkUnread'
  }
  $m = Get-Mail $ns
  if ($add.Count -or $remove.Count) {
    $cats = New-Object System.Collections.ArrayList
    foreach ($c in (Split-Categories $m.Categories)) {
      if ($remove -notcontains $c -and -not $cats.Contains($c)) { [void]$cats.Add($c) }
    }
    foreach ($c in $add) {
      if (-not $cats.Contains($c)) { [void]$cats.Add($c) }
      # Register new names in the master category list so Outlook shows them normally.
      $known = $null
      try { $known = $ns.Categories.Item($c) } catch { }
      if (-not $known) { try { [void]$ns.Categories.Add($c) } catch { } }
    }
    $m.Categories = ($cats.ToArray() -join ', ')
  }
  if ($Flag) { $m.MarkAsTask(4) }            # olMarkNoDate
  if ($Unflag) { $m.ClearTaskFlag() }
  if ($FlagComplete) { $m.FlagStatus = 1 }   # olFlagComplete
  if ($MarkRead) { $m.UnRead = $false }
  if ($MarkUnread) { $m.UnRead = $true }
  $m.Save()
  Emit ([ordered]@{ action = 'marked'; message = (Mail-Record $m) })
}

function Cmd-MailRead($ns) {
  $m = Get-Mail $ns
  $r = Mail-Record $m
  try { $r['sent'] = Fmt $m.SentOn } catch { }
  try { $r['recipients'] = Recipient-List $m.Recipients $false } catch { }
  try { $r['cc'] = [string]$m.CC } catch { }
  try { $r['importance'] = @('low', 'normal', 'high')[[int]$m.Importance] } catch { }
  try { $r['categories'] = [string]$m.Categories } catch { }
  $files = New-Object System.Collections.ArrayList
  $saved = New-Object System.Collections.ArrayList
  if ($SaveAttachments) {
    if (-not (Test-Path -LiteralPath $SaveAttachments -PathType Container)) { Die 3 "-SaveAttachments folder not found: $SaveAttachments" }
    $dir = (Resolve-Path -LiteralPath $SaveAttachments).ProviderPath
  }
  try {
    for ($i = 1; $i -le $m.Attachments.Count; $i++) {
      $at = $m.Attachments.Item($i)
      [void]$files.Add([ordered]@{ index = $i; name = [string]$at.FileName; size = [int]$at.Size })
      if ($SaveAttachments -and [int]$at.Type -ne 6) {
        # The sender chooses the file name: keep only a safe leaf name inside $dir.
        $name = [IO.Path]::GetFileName(([string]$at.FileName).Replace('/', '\'))
        foreach ($c in [IO.Path]::GetInvalidFileNameChars()) { $name = $name.Replace([string]$c, '_') }
        if (-not $name -or $name -eq '.' -or $name -eq '..') { $name = "attachment_$i" }
        $target = [IO.Path]::GetFullPath((Join-Path $dir $name))
        if (-not $target.StartsWith($dir.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
          Warn "Skipped unsafe attachment name: $($at.FileName)"; continue
        }
        if (Test-Path -LiteralPath $target) { Warn "Skipped existing file: $target"; continue }
        $at.SaveAsFile($target)
        [void]$saved.Add($target)
      }
    }
  } catch { Warn "Attachments: $($_.Exception.Message)" }
  $r['attachmentList'] = @($files.ToArray())
  if ($SaveAttachments) { $r['saved'] = @($saved.ToArray()) }
  $r['body'] = [string]$m.Body
  Emit ([ordered]@{ message = $r })
}

function Set-MailBody($m, $Text, [bool]$Prepend) {
  if (-not $Text) { return }
  $Text = [string]$Text
  if ($Html -and -not $Prepend) { $m.HTMLBody = $Text; return }
  if ([int]$m.BodyFormat -eq 2 -or $Html) {
    $frag = if ($Html) { $Text } else { '<div>' + (Html-Escape $Text) + '</div>' }
    if ($Prepend) {
      $h = [string]$m.HTMLBody
      $mt = [regex]::Match($h, '<body[^>]*>', 'IgnoreCase')
      if ($mt.Success) { $m.HTMLBody = $h.Insert($mt.Index + $mt.Length, $frag + '<br>') }
      else { $m.HTMLBody = $frag + '<br>' + $h }
    } else { $m.HTMLBody = $frag }
  } else {
    if ($Prepend) { $m.Body = $Text + "`r`n`r`n" + [string]$m.Body } else { $m.Body = $Text }
  }
}

function Finish-Mail($ns, $m, [bool]$DoSend) {
  if ($Display) { $m.Display(); return 'displayed' }
  if ($DoSend) {
    Resolve-Or-Die $m
    $m.Send()
    if ($script:Started) { Sync-Outlook $ns 'after send' }
    return 'sent'
  }
  $m.Save()
  return 'draft'
}

function Mail-Summary($m, [string]$Action) {
  $r = [ordered]@{ action = $Action; subject = [string]$m.Subject; to = [string]$m.To; cc = [string]$m.CC }
  if ($Action -ne 'sent') { try { $r['id'] = [string]$m.EntryID } catch { } }
  return $r
}

function Cmd-MailCompose($app, $ns, [bool]$SendNow) {
  if ($SendNow -and -not ($Send -or $Display)) { Die 3 'Pass -Send to send the message, or -Display to review it in Outlook' }
  if ($SendNow -and $Id) {
    if ($To -or $Cc -or $Bcc -or $Subject -or $BodyFile -or $BodyStdin -or $Attach) { Die 3 'mail-send -Id sends the draft as it is; edit it in Outlook or create a new draft' }
    $m = Get-Mail $ns
    if ($m.Sent) { Die 3 'This message was already sent' }
    if ($Display) { $m.Display(); Emit (Mail-Summary $m 'displayed'); return }
    Resolve-Or-Die $m
    $summary = Mail-Summary $m 'sent'
    $m.Send()
    if ($script:Started) { Sync-Outlook $ns 'after send' }
    Emit $summary
    return
  }
  Need $To 'To'; Need $Subject 'Subject'
  $m = $app.CreateItem(0)
  $m.Subject = $Subject
  Add-Recipients $m $To 1
  Add-Recipients $m $Cc 2
  Add-Recipients $m $Bcc 3
  Set-MailBody $m (Read-Body) $false
  Add-Attachments $m
  $action = Finish-Mail $ns $m $SendNow
  Emit (Mail-Summary $m $action)
}

function Cmd-MailReply($ns, [bool]$Forward) {
  $orig = Get-Mail $ns
  if ($Forward) { Need $To 'To'; $m = $orig.Forward(); Add-Recipients $m $To 1; Add-Recipients $m $Cc 2 }
  elseif ($All) { $m = $orig.ReplyAll(); Add-Recipients $m $Cc 2 }
  else { $m = $orig.Reply(); Add-Recipients $m $Cc 2 }
  Set-MailBody $m (Read-Body) $true
  Add-Attachments $m
  $action = Finish-Mail $ns $m ([bool]$Send)
  Emit (Mail-Summary $m $action)
}

# ---------------------------------------------------------------- status

function Cmd-Status($app, $ns) {
  $p = Get-ItemProperty $PrefKey -Name UseNewOutlook -ErrorAction SilentlyContinue
  Emit ([ordered]@{
    outlookVersion = [string]$app.Version
    profile        = [string]$ns.CurrentProfileName
    defaultStore   = [string]$ns.DefaultStore.DisplayName
    connectionMode = [int]$ns.ExchangeConnectionMode
    startedByScript = $script:Started
    useNewOutlook  = if ($p) { [int]$p.UseNewOutlook } else { $null }
    toggleFlipped  = [bool]$script:Flipped
  })
}

# ---------------------------------------------------------------- arguments

# Parsed by hand so that every usage error is reported as JSON with exit 3
# (PowerShell's own binder fails before the script runs).
$ValueOptions = @('Id', 'Occurrence', 'Start', 'End', 'Subject', 'Location', 'BodyFile',
  'Required', 'Optional', 'RemoveAttendees', 'ShowAs', 'Reminder', 'Categories', 'Response',
  'To', 'Cc', 'Bcc', 'Attach', 'Folder', 'Top', 'Since', 'Until', 'From', 'Query', 'SaveAttachments',
  'Repeat', 'RepeatUntil', 'RepeatCount', 'MessageId', 'SaveTo', 'Format', 'Category', 'ExcludeCategory',
  'AddCategories', 'RemoveCategories')
$SwitchOptions = @('Series', 'AllDay', 'Html', 'All', 'Send', 'Display', 'Unread',
  'Details', 'IncludeCancelled', 'NoSync', 'BodyStdin', 'Flagged', 'Flag', 'Unflag', 'FlagComplete',
  'MarkRead', 'MarkUnread')

foreach ($n in $ValueOptions) { Set-Variable -Name $n -Value $null -Scope Script }
foreach ($n in $SwitchOptions) { Set-Variable -Name $n -Value $false -Scope Script }
$Folder = 'inbox'; $Top = '20'; $Command = $null; $CategoriesGiven = $false

function Parse-Arguments([object[]]$Argv) {
  $i = 0
  while ($i -lt $Argv.Count) {
    $a = [string]$Argv[$i]
    if ($a -notmatch '^-[A-Za-z]+$') {
      if ($null -eq $script:Command) { $script:Command = $a.ToLower(); $i++; continue }
      Die 3 "Unexpected argument '$a'"
    }
    $name = $a.Substring(1)
    $sw = $SwitchOptions | Where-Object { $_ -eq $name }
    $val = $ValueOptions | Where-Object { $_ -eq $name }
    if ($sw) { Set-Variable -Name $sw -Value $true -Scope Script; $i++; continue }
    if (-not $val) { Die 3 "Unknown option '$a'" }
    if ($i + 1 -ge $Argv.Count) { Die 3 "Option '$a' needs a value" }
    Set-Variable -Name $val -Value ([string]$Argv[$i + 1]) -Scope Script
    if ($val -eq 'Categories') { $script:CategoriesGiven = $true }
    $i += 2
  }
}

# ---------------------------------------------------------------- main

$Commands = @('status', 'events', 'event', 'event-create', 'event-update', 'event-delete',
  'event-respond', 'mail-list', 'mail-read', 'mail-save', 'mail-mark', 'mail-draft', 'mail-send', 'mail-reply',
  'mail-forward')
$Writes = @('event-create', 'event-update', 'event-delete', 'event-respond',
  'mail-mark', 'mail-draft', 'mail-send', 'mail-reply', 'mail-forward')

# Release every COM reference before the process exits. References left to
# DCOM's garbage collection stay open inside Outlook for minutes, and a later
# command editing the same item can then corrupt it (seen with recurring
# series).
function Release-Com {
  foreach ($n in @('app', 'ns')) { Set-Variable -Name $n -Value $null -Scope Script -ErrorAction SilentlyContinue }
  [GC]::Collect()
  [GC]::WaitForPendingFinalizers()
  [GC]::Collect()
  [GC]::WaitForPendingFinalizers()
}

$exitCode = 0
try {
  Parse-Arguments $args
  if (-not $Command) { Die 3 ("Missing command. One of: " + ($Commands -join ', ')) }
  if ($Commands -notcontains $Command) { Die 3 "Unknown command '$Command'. One of: $($Commands -join ', ')" }
  if ($Send -and $Display) { Die 3 'Use either -Send or -Display, not both' }
  if (($Repeat -or $RepeatUntil -or $RepeatCount) -and $Command -ne 'event-create') { Die 3 '-Repeat options only apply to event-create' }

  $app = Connect-Outlook
  $ns = $app.GetNamespace('MAPI')
  if ($script:Started) { Check-Outbox $ns }
  if ($script:Started -and -not $NoSync -and $Writes -notcontains $Command -and $Command -ne 'status') {
    Sync-Outlook $ns 'before reading' $true
  }

  switch ($Command) {
    'status'        { Cmd-Status $app $ns }
    'events'        { Cmd-Events $ns }
    'event'         { Cmd-Event $ns }
    'event-create'  { Cmd-EventCreate $app $ns }
    'event-update'  { Cmd-EventUpdate $app $ns }
    'event-delete'  { Cmd-EventDelete $ns }
    'event-respond' { Cmd-EventRespond $ns }
    'mail-list'     { Cmd-MailList $ns }
    'mail-read'     { Cmd-MailRead $ns }
    'mail-save'     { Cmd-MailSave $ns }
    'mail-mark'     { Cmd-MailMark $ns }
    'mail-draft'    { Cmd-MailCompose $app $ns $false }
    'mail-send'     { Cmd-MailCompose $app $ns $true }
    'mail-reply'    { Cmd-MailReply $ns $false }
    'mail-forward'  { Cmd-MailReply $ns $true }
  }
} catch {
  $ex = $_.Exception
  while ($ex.InnerException -and -not $ex.Data.Contains('exit')) { $ex = $ex.InnerException }
  $code = if ($ex.Data.Contains('exit')) { [int]$ex.Data['exit'] } else { 1 }
  $err = [ordered]@{ success = $false; error = $ex.Message }
  if ($script:Warnings.Count) { $err['warnings'] = @($script:Warnings.ToArray()) }
  [Console]::Error.WriteLine(($err | ConvertTo-Json -Compress -Depth 4))
  $exitCode = $code
} finally {
  Release-Com
}
exit $exitCode
