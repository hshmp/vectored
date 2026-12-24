# Runs the frontier comparison: Vectored against Pandas, Polars and DuckDB
# on the same 1M-row workloads, each on one core and on every core where
# the library can, and writes a table of the results.
#
#   ./benchmarks/run_frontier.ps1
#   ./benchmarks/run_frontier.ps1 -Python py -Output results/mine.md
param(
  [string]$Python = "python",
  [string]$Output
)

$ErrorActionPreference = "Stop"
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
if ([string]::IsNullOrWhiteSpace($Output)) {
  $Output = Join-Path $PSScriptRoot "results\frontier-$stamp.md"
}
$outputPath = [System.IO.Path]::GetFullPath($Output)
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $outputPath) | Out-Null

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("vectored-frontier-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $tempRoot | Out-Null
$exePath = Join-Path $tempRoot "frontier.exe"
$script = Join-Path $PSScriptRoot "frontier_python.py"
$lines = @()

try {
  Push-Location $repoRoot
  try {
    & dart pub get --directory benchmarks | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Fetching the benchmark packages failed." }
    Write-Host "Compiling Vectored..."
    & dart compile exe benchmarks/frontier_benchmark.dart -o $exePath | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Dart compilation failed." }
    foreach ($cores in @("1", "all")) {
      Write-Host "Running Vectored ($cores)..."
      $lines += & $exePath $cores
      if ($LASTEXITCODE -ne 0) { throw "Vectored ($cores) failed." }
    }

    $runs = @(
      @{ Library = "pandas"; Cores = "1 core"; Env = @{} },
      @{ Library = "polars"; Cores = "1 core"; Env = @{ POLARS_MAX_THREADS = "1" } },
      @{ Library = "polars"; Cores = "all cores"; Env = @{} },
      @{ Library = "duckdb"; Cores = "1 core"; Env = @{} },
      @{ Library = "duckdb"; Cores = "all cores"; Env = @{} }
    )
    foreach ($run in $runs) {
      Write-Host "Running $($run.Library) ($($run.Cores))..."
      foreach ($key in $run.Env.Keys) { Set-Item "env:$key" $run.Env[$key] }
      try {
        $lines += & $Python $script $run.Library $run.Cores
        if ($LASTEXITCODE -ne 0) { throw "$($run.Library) failed." }
      } finally {
        foreach ($key in $run.Env.Keys) { Remove-Item "env:$key" -ErrorAction SilentlyContinue }
      }
    }
  } finally {
    Pop-Location
  }

  # one row per operation, one column per library run
  $results = foreach ($line in $lines) {
    $library, $operation, $ms = $line -split '\|'
    [pscustomobject]@{ Library = $library; Operation = $operation; Ms = [double]$ms }
  }
  $libraries = @($results | Select-Object -ExpandProperty Library -Unique)
  $operations = @($results | Select-Object -ExpandProperty Operation -Unique)
  $table = @("| Operation (ms) | " + ($libraries -join " | ") + " |")
  $table += "|---|" + (($libraries | ForEach-Object { "---" }) -join "|") + "|"
  foreach ($operation in $operations) {
    $cells = foreach ($library in $libraries) {
      $hit = $results | Where-Object { $_.Library -eq $library -and $_.Operation -eq $operation }
      if ($hit) { "{0:0.###}" -f $hit.Ms } else { "" }
    }
    $table += "| $operation | " + ($cells -join " | ") + " |"
  }
  $header = "# Frontier benchmark, $stamp`n`n1M rows, 2 warm-up runs then the median of 7 (edits: 200 per run, median of 3), results materialized. Vectored runs each mode in its own process after one untimed pass of the whole suite; all cores means a worker pool with one worker per core.`n"
  Set-Content -Path $outputPath -Value ($header + "`n" + ($table -join "`n"))
  $results | Export-Csv -NoTypeInformation -Path ([System.IO.Path]::ChangeExtension($outputPath, ".csv"))
  Write-Host ""
  $table | Write-Host
  Write-Host "`nWrote $outputPath"
} finally {
  Remove-Item -Recurse -Force $tempRoot -ErrorAction SilentlyContinue
}
