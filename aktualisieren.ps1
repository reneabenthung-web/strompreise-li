# Holt die Day-Ahead-Strompreise der EPEX Spot Schweiz und den EUR/CHF-Kurs
# und baut daraus strompreise.html. Tageswerte seit 2015 werden in verlauf.json gesammelt.
# Bei einem Fehler bleiben die alten Dateien erhalten.

$ErrorActionPreference = 'Stop'
$ordner  = $PSScriptRoot
$vorlage = Join-Path $ordner 'vorlage.html'
$ziel    = Join-Path $ordner 'strompreise.html'
$verlauf = Join-Path $ordner 'verlauf.json'
$stundenOrdner = Join-Path $ordner 'stunden'   # Stundenpreise je Jahr: stunden/2015.json ...
$log     = Join-Path $ordner 'aktualisieren.log'
$inv     = [Globalization.CultureInfo]::InvariantCulture
$ersterTag = [datetime]'2015-01-01'

function Schreibe-Log($text) {
    $zeile = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '  ' + $text
    Add-Content -Path $log -Value $zeile -Encoding UTF8
    Write-Output $zeile
}

function Hole($url) {
    for ($versuch = 1; $versuch -le 4; $versuch++) {
        try {
            $antwort = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 120
            return [Text.Encoding]::UTF8.GetString($antwort.RawContentStream.ToArray())
        } catch {
            if ($versuch -eq 4) { throw }
            Start-Sleep -Seconds (20 * $versuch)   # z. B. bei "Too Many Requests"
        }
    }
}

# Ersatzquelle, wenn Energy-Charts ausfällt: SMARD (Bundesnetzagentur), Reihe 259 = Day-Ahead Schweiz.
# Wochendateien in Viertelstunden; Ergebnis im gleichen Format wie Energy-Charts.
function Hole-Smard([datetime]$von) {
    $basis = 'https://www.smard.de/app/chart_data/259/DE/'
    $ab = [DateTimeOffset]::new([TimeZoneInfo]::ConvertTimeToUtc([DateTime]::SpecifyKind($von, 'Unspecified'), $tz)).ToUnixTimeSeconds()
    $wochen = @((Hole ($basis + 'index_quarterhour.json') | ConvertFrom-Json).timestamps | Where-Object { $_ / 1000 -gt $ab - 8 * 86400 } | Sort-Object)
    $ts = New-Object System.Collections.Generic.List[string]
    $ps = New-Object System.Collections.Generic.List[string]
    foreach ($woche in $wochen) {
        foreach ($wert in (Hole ($basis + "259_DE_quarterhour_$woche.json") | ConvertFrom-Json).series) {
            $s = [long]($wert[0] / 1000)
            if ($s -lt $ab -or $null -eq $wert[1]) { continue }
            $ts.Add([string]$s); $ps.Add((Zahl $wert[1]))
        }
    }
    if ($ts.Count -eq 0) { throw 'SMARD lieferte keine Preise' }
    return '{"unix_seconds":[' + ($ts -join ',') + '],"price":[' + ($ps -join ',') + ']}'
}

function Zahl($wert) { if ($null -eq $wert) { 'null' } else { ([double]$wert).ToString('0.###', $inv) } }

# Zeitzone Zürich (Windows- und Linux-Name)
try { $tz = [TimeZoneInfo]::FindSystemTimeZoneById('Europe/Zurich') }
catch { $tz = [TimeZoneInfo]::FindSystemTimeZoneById('W. Europe Standard Time') }

# Summiert Preise je Kalendertag (Zürcher Zeit): Base = zeitgewichteter Schnitt,
# Peak = Montag–Freitag 08–20 Uhr, dazu Min und Max. Zusätzlich Stundenwerte je Tag in $stunden.
function Sammle-Tage($preise, $tage, $stunden) {
    $ts = $preise.unix_seconds; $ps = $preise.price
    for ($i = 0; $i -lt $ts.Count; $i++) {
        if ($null -eq $ps[$i]) { continue }
        $dauer = if ($i + 1 -lt $ts.Count) { [Math]::Min($ts[$i + 1] - $ts[$i], 3600) } else { 3600 }
        $lokal = [TimeZoneInfo]::ConvertTimeFromUtc([DateTimeOffset]::FromUnixTimeSeconds($ts[$i]).UtcDateTime, $tz)
        $tag = $lokal.ToString('yyyy-MM-dd')
        $p = [double]$ps[$i]
        $e = $tage[$tag]
        if ($null -eq $e) { $e = @{ s = 0.0; d = 0.0; ps = 0.0; pd = 0.0; min = $p; max = $p }; $tage[$tag] = $e }
        $e.s += $p * $dauer; $e.d += $dauer
        if ($p -lt $e.min) { $e.min = $p }
        if ($p -gt $e.max) { $e.max = $p }
        $wt = [int]$lokal.DayOfWeek
        if ($wt -ge 1 -and $wt -le 5 -and $lokal.Hour -ge 8 -and $lokal.Hour -lt 20) { $e.ps += $p * $dauer; $e.pd += $dauer }
        $h = $stunden[$tag]
        if ($null -eq $h) { $h = @{}; $stunden[$tag] = $h }
        $hs = [long]$ts[$i] - ([long]$ts[$i] % 3600)   # Viertelstunden zur Stunde zusammenfassen
        if ($h.ContainsKey($hs)) { $h[$hs][0] += $p; $h[$hs][1]++ } else { $h[$hs] = @($p, 1) }
    }
}

try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $heute = [TimeZoneInfo]::ConvertTimeFromUtc((Get-Date).ToUniversalTime(), $tz).Date

    # Bisherigen Verlauf laden: Zeilen [Tag, Base, Peak, Min, Max, EUR/CHF]
    $zeilen = [ordered]@{}
    if (Test-Path $verlauf) {
        foreach ($z in (Get-Content $verlauf -Raw -Encoding UTF8 | ConvertFrom-Json).tage) { $zeilen[$z[0]] = $z }
    }
    $neu = $zeilen.Count -eq 0

    # Aktuelle Preise: letzte 31 Tage bis übermorgen
    $start = $heute.AddDays(-31).ToString('yyyy-MM-dd')
    $ende  = $heute.AddDays(2).ToString('yyyy-MM-dd')
    try {
        $aktuellJson = Hole "https://api.energy-charts.info/price?bzn=CH&start=$start&end=$ende"
    } catch {
        Schreibe-Log ("Energy-Charts nicht erreichbar (" + $_.Exception.Message + "), nehme SMARD")
        $aktuellJson = Hole-Smard $heute.AddDays(-31)
    }
    $aktuell = $aktuellJson | ConvertFrom-Json

    $tage = @{}
    $stunden = @{}
    Sammle-Tage $aktuell $tage $stunden

    # Jahre nachladen: beim ersten Lauf alle seit 2015, sonst nur Jahre ohne Stundendatei
    if (-not (Test-Path $stundenOrdner)) { New-Item -ItemType Directory -Path $stundenOrdner | Out-Null }
    $fruehestesJahr = $null
    for ($jahr = $ersterTag.Year; $jahr -le $heute.Year; $jahr++) {
        if (-not $neu -and (Test-Path (Join-Path $stundenOrdner "$jahr.json"))) { continue }
        $von = "$jahr-01-01"; $bis = "$jahr-12-31"
        if ($jahr -eq $heute.Year) { $bis = $start }
        if ($bis -le $von) { continue }   # Jahresanfang: die letzten 31 Tage decken das neue Jahr schon ab
        Write-Output "Lade Verlauf $jahr ..."
        Sammle-Tage ((Hole "https://api.energy-charts.info/price?bzn=CH&start=$von&end=$bis") | ConvertFrom-Json) $tage $stunden
        if ($null -eq $fruehestesJahr) { $fruehestesJahr = $jahr }
        Start-Sleep -Seconds 3
    }

    # Wechselkurse je Tag (EZB, nur Werktage; sonst gilt der letzte bekannte Kurs)
    $fxVon = if ($null -ne $fruehestesJahr) { ([datetime]"$fruehestesJahr-01-01").AddDays(-7) } else { $heute.AddDays(-40) }
    $fx = Hole ("https://api.frankfurter.dev/v1/" + $fxVon.ToString('yyyy-MM-dd') + ".." + $heute.ToString('yyyy-MM-dd') + "?base=EUR&symbols=CHF") | ConvertFrom-Json
    $kurse = @{}
    foreach ($eigenschaft in $fx.rates.PSObject.Properties) { $kurse[$eigenschaft.Name] = [double]$eigenschaft.Value.CHF }
    $kursTage = @($kurse.Keys | Sort-Object)
    $letzterKursTag = $kursTage[-1]
    $kurs = $kurse[$letzterKursTag]

    # Abgeschlossene Tage (vor heute) in den Verlauf übernehmen; Tage und Kurse laufen beide sortiert
    $heuteText = $heute.ToString('yyyy-MM-dd')
    $ki = 0; $tagesKurs = $null
    foreach ($tag in ($tage.Keys | Where-Object { $_ -lt $heuteText -and $_ -ge '2015-01-01' } | Sort-Object)) {
        while ($ki -lt $kursTage.Count -and $kursTage[$ki] -le $tag) { $tagesKurs = $kurse[$kursTage[$ki]]; $ki++ }
        $e = $tage[$tag]
        $peak = if ($e.pd -gt 0) { $e.ps / $e.pd } else { $null }
        $zeilen[$tag] = @($tag, ($e.s / $e.d), $peak, $e.min, $e.max, $tagesKurs)
    }

    $sortiert = @($zeilen.Keys | Sort-Object)
    $verlaufJson = '[' + (($sortiert | ForEach-Object {
        $z = $zeilen[$_]
        '["' + $z[0] + '",' + (Zahl $z[1]) + ',' + (Zahl $z[2]) + ',' + (Zahl $z[3]) + ',' + (Zahl $z[4]) + ',' + (Zahl $z[5]) + ']'
    }) -join ",`n") + ']'

    # Stundenwerte je Jahr: eine Zeile pro Tag, "Tag":[Start als Unixzeit, Preis je Stunde ...] in EUR/MWh
    $jahre = @{}
    foreach ($tag in $stunden.Keys) { if ($tag -lt $heuteText -and $tag -ge '2015-01-01') { $jahre[$tag.Substring(0, 4)] = $true } }
    $stundenDateien = @{}
    foreach ($jahr in $jahre.Keys) {
        $datei = Join-Path $stundenOrdner "$jahr.json"
        $tageText = @{}
        if (Test-Path $datei) {
            foreach ($zeile in [IO.File]::ReadAllLines($datei)) { if ($zeile -match '^"(\d{4}-\d\d-\d\d)":(\[[^\]]*\])') { $tageText[$Matches[1]] = $Matches[2] } }
        }
        foreach ($tag in $stunden.Keys) {
            if (-not $tag.StartsWith($jahr) -or $tag -ge $heuteText) { continue }
            $h = $stunden[$tag]
            $keys = @($h.Keys | Sort-Object)
            $werte = New-Object System.Collections.Generic.List[string]
            $werte.Add([string]$keys[0])
            for ($s = [long]$keys[0]; $s -le [long]$keys[-1]; $s += 3600) {
                if ($h.ContainsKey($s)) { $werte.Add((Zahl ([Math]::Round($h[$s][0] / $h[$s][1], 2)))) } else { $werte.Add('null') }
            }
            $tageText[$tag] = '[' + ($werte -join ',') + ']'
        }
        $stundenDateien[$datei] = "{`n" + ((@($tageText.Keys | Sort-Object) | ForEach-Object { '"' + $_ + '":' + $tageText[$_] }) -join ",`n") + "`n}"
    }

    $kursText = $kurs.ToString($inv)
    $jetzt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')

    # Netztarif (gemeinsam für Seite und Loxone-Schnittstelle)
    $netzJson = [IO.File]::ReadAllText((Join-Path $ordner 'netztarif.json'), [Text.Encoding]::UTF8)
    $netz = $netzJson | ConvertFrom-Json
    function Netz-Teil($name, $fenster) { [double](@($netz.teile | Where-Object { $_.name -eq $name })[0].$fenster) }
    function Netz-Fenster([datetime]$lokal) {
        if ($netz.winterMonate -notcontains $lokal.Month) { return 'sommer' }
        if ($lokal.Hour -ge $netz.hochlastVon -and $lokal.Hour -lt $netz.hochlastBis) { return 'hochlast' }
        return 'winter'
    }

    # Loxone-Schnittstelle: Stundenpreise von heute und morgen in Rp./kWh (Energie zum EZB-Kurs + Netz + EEG)
    $stundenE = @{}
    for ($i = 0; $i -lt $aktuell.unix_seconds.Count; $i++) {
        if ($null -eq $aktuell.price[$i]) { continue }
        $lokal = [TimeZoneInfo]::ConvertTimeFromUtc([DateTimeOffset]::FromUnixTimeSeconds($aktuell.unix_seconds[$i]).UtcDateTime, $tz)
        $k = $lokal.ToString('yyyy-MM-dd HH')
        if (-not $stundenE.ContainsKey($k)) { $stundenE[$k] = @(0.0, 0) }
        $stundenE[$k][0] += [double]$aktuell.price[$i]; $stundenE[$k][1]++
    }
    $jetztLokal = [TimeZoneInfo]::ConvertTimeFromUtc((Get-Date).ToUniversalTime(), $tz)
    $f2 = { param($v) if ($null -eq $v) { 'nan' } else { ([double]$v).ToString('0.00', $inv) } }
    $lx = New-Object System.Collections.Generic.List[string]
    $lxJson = New-Object System.Collections.Generic.List[string]
    function Stunde-Werte([datetime]$tag, [int]$h) {
        $k = $tag.ToString('yyyy-MM-dd') + ' ' + $h.ToString('00')
        if (-not $stundenE.ContainsKey($k)) { return $null }
        $e = $stundenE[$k][0] / $stundenE[$k][1] * $kurs / 10
        if ($tag.Year -ne [int]$netz.jahr) { return @{ e = $e; netz = $null; eeg = $null; total = $null; fenster = '' } }
        $fe = Netz-Fenster ($tag.AddHours($h))
        $n = (Netz-Teil 'Arbeitspreis' $fe) + (Netz-Teil 'Zuschlag Hochlastzeit' $fe) + (Netz-Teil 'Swissgrid Systemdienstleistungen' $fe) + (Netz-Teil 'Swissgrid Stromreserve' $fe)
        $g = Netz-Teil 'Förderabgabe EEG' $fe
        return @{ e = $e; netz = $n; eeg = $g; total = $e + $n + $g; fenster = $fe }
    }
    $jw = Stunde-Werte $heute $jetztLokal.Hour
    $lx.Add('stand=' + $jetztLokal.ToString('yyyy-MM-dd HH:mm'))
    $lx.Add('stunde=' + $jetztLokal.Hour)
    $lx.Add('netztarif_jahr=' + $netz.jahr)
    $lx.Add('eurchf=' + $kurs.ToString('0.0000', $inv))
    foreach ($n in 'e', 'netz', 'eeg', 'total') {
        $name = @{ e = 'jetzt_energie'; netz = 'jetzt_netz'; eeg = 'jetzt_eeg'; total = 'jetzt_total' }[$n]
        $lx.Add($name + '=' + (& $f2 ($(if ($jw) { $jw[$n] } else { $null }))))
    }
    $lx.Add('jetzt_winter=' + $(if ($jw -and $jw.fenster -ne 'sommer') { 1 } else { 0 }))
    $lx.Add('jetzt_hochlast=' + $(if ($jw -and $jw.fenster -eq 'hochlast') { 1 } else { 0 }))
    foreach ($tagInfo in @(@('h', $heute, 'heute'), @('m', $heute.AddDays(1), 'morgen'))) {
        $praefix = $tagInfo[0]; $tag = $tagInfo[1]
        $totale = @(); $stundenMitWert = @(); $jsonStunden = @()
        for ($h = 0; $h -lt 24; $h++) {
            $w = Stunde-Werte $tag $h
            $lx.Add('total_' + $praefix + $h.ToString('00') + '=' + (& $f2 ($(if ($w) { $w.total } else { $null }))))
            $lx.Add('energie_' + $praefix + $h.ToString('00') + '=' + (& $f2 ($(if ($w) { $w.e } else { $null }))))
            if ($w -and $null -ne $w.total) { $totale += $w.total; $stundenMitWert += $h }
            if ($w) { $jsonStunden += '{"stunde":' + $h + ',"energie":' + (& $f2 $w.e) + ',"netz":' + (& $f2 $w.netz).Replace('nan', 'null') + ',"eeg":' + (& $f2 $w.eeg).Replace('nan', 'null') + ',"total":' + (& $f2 $w.total).Replace('nan', 'null') + ',"fenster":"' + $w.fenster + '"}' }
        }
        $lx.Add($tagInfo[2] + '_verfuegbar=' + $(if ($totale.Count) { 1 } else { 0 }))
        if ($totale.Count) {
            $min = ($totale | Measure-Object -Minimum).Minimum
            $lx.Add($tagInfo[2] + '_min=' + (& $f2 $min))
            $lx.Add($tagInfo[2] + '_max=' + (& $f2 ($totale | Measure-Object -Maximum).Maximum))
            $lx.Add($tagInfo[2] + '_avg=' + (& $f2 ($totale | Measure-Object -Average).Average))
            $lx.Add($tagInfo[2] + '_guenstigste_stunde=' + $stundenMitWert[[array]::IndexOf($totale, $min)])
        }
        $lxJson.Add('"' + $tagInfo[2] + '":[' + ($jsonStunden -join ',') + ']')
    }
    $loxoneTxt = ($lx -join "`r`n") + "`r`n"
    $loxoneJson = '{"stand":"' + $jetztLokal.ToString('yyyy-MM-ddTHH:mm') + '","einheit":"Rp./kWh exkl. MWST","eurchf":' + $kurs.ToString('0.0000', $inv) +
                  ',"netztarif_jahr":' + $netz.jahr + ',' + ($lxJson -join ',') + '}'

    $daten = '{"generated":"' + $jetzt + '","eurchf":' + $kursText + ',"eurchfDate":"' + $letzterKursTag +
             '","zones":{"CH":' + $aktuellJson + '},"verlauf":' + $verlaufJson + ',"netz":' + $netzJson + '}'

    $html = [IO.File]::ReadAllText($vorlage, [Text.Encoding]::UTF8)
    $html = $html.Replace('/*DATEN*/', $daten.Replace('</', '<\/'))
    $utf8 = New-Object Text.UTF8Encoding $false
    [IO.File]::WriteAllText($ziel + '.tmp', $html, $utf8)
    [IO.File]::WriteAllText($verlauf + '.tmp', '{"tage":' + $verlaufJson + '}', $utf8)
    Move-Item -Path ($ziel + '.tmp') -Destination $ziel -Force
    Move-Item -Path ($verlauf + '.tmp') -Destination $verlauf -Force
    [IO.File]::WriteAllText((Join-Path $ordner 'loxone.txt'), $loxoneTxt, $utf8)
    [IO.File]::WriteAllText((Join-Path $ordner 'loxone.json'), $loxoneJson, $utf8)
    foreach ($datei in $stundenDateien.Keys) {
        [IO.File]::WriteAllText($datei + '.tmp', $stundenDateien[$datei], $utf8)
        Move-Item -Path ($datei + '.tmp') -Destination $datei -Force
    }

    Schreibe-Log ("OK: Preise bis $ende geholt, Verlauf " + $sortiert[0] + " bis " + $sortiert[-1] + ", 1 EUR = $kursText CHF")
} catch {
    Schreibe-Log ("FEHLER: " + $_.Exception.Message)
    exit 1
}
