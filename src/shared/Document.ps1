# Writing a file a caller asked for, and a file name as the URI a SARIF log needs.
#
# This file is the same, byte for byte, in Fortigi/PSComplexity and Fortigi/PSMutant. Change it in
# both; PSComplexity compares the two folders every week. It calls nothing outside its folder, and its
# names carry neither module's prefix.

function Save-SharedDocument {
    # A JSON document -- a report, a SARIF log, a baseline -- written through Save-SharedText.
    [OutputType([void])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Document,
        [Parameter(Mandatory)] [string]$Path
    )
    # Deep enough for SARIF, which is the deeper of the two formats by a long way: a result
    # reaches root > runs > run > results > result > locations > location > physicalLocation >
    # artifactLocation > uri, nine levels down. The modules' own reports need six.
    #
    # ConvertTo-Json truncates past its depth SILENTLY, replacing the tail with its text -- so the
    # file stays valid JSON and stops matching its schema, and nobody is told. Asserted rather than
    # trusted, because the next nested field can pass any depth.
    #
    # Asked by serialising it again as deep as PowerShell goes, which gives the same text exactly
    # when nothing was cut off. Not by looking for a .NET type name in the text: a text a person
    # wrote can hold one.
    # WarningAction, because PowerShell's own warning names a depth and not the file, and 7.0 has none.
    $depth = 12
    $json = $Document | ConvertTo-Json -Depth $depth -WarningAction SilentlyContinue
    if ($json -ne ($Document | ConvertTo-Json -Depth 100 -WarningAction SilentlyContinue)) {
        throw "Refusing to write $Path : ConvertTo-Json truncated the document at $depth levels. Raise the depth in Save-SharedDocument."
    }
    Save-SharedText -Path $Path -Text ($json + [System.Environment]::NewLine)
}

function Save-SharedText {
    # The one function that writes a file: the folder made if missing, and a write that fails
    # failing the run.
    [OutputType([void])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Text,
        [Parameter(Mandatory)] [string]$Path
    )
    # Resolved by PowerShell, once, for the folder and the file alike. .NET resolves a relative path
    # against the directory the PROCESS started in, which Set-Location does not move, and does not
    # know a PowerShell drive -- so it would make the folder in one place and the write look in another.
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    # A folder that does not exist yet is an ordinary thing to ask for -- reports/ on a fresh clone,
    # or an artifacts directory a CI step has not made.
    [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($full)) | Out-Null
    # ErrorAction Stop because Set-Content fails non-terminatingly by default: an unwritable
    # path would otherwise leave the run green and the artefact absent.
    Set-Content -LiteralPath $full -Value $Text -NoNewline -Encoding utf8 -ErrorAction Stop
}

function Get-SharedSarifUri {
    # A record's File, with forward slashes, as the URI SARIF asks for. As written, `x#1.ps1` would end at the `#` and a
    # literal `%41` would be read as another letter. A full path that starts with a drive letter gets
    # its scheme, or `C:` would be read as one; so does a share, whose server is the URI's host.
    [OutputType([string])]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$File,
        # Whether a letter and a colon are a drive on this system. Elsewhere `c:` is an ordinary folder.
        [bool]$HasDrive = $IsWindows
    )
    $escaped = ($File -split '/' | ForEach-Object { [System.Uri]::EscapeDataString($_) }) -join '/'
    if ($HasDrive) { $escaped = $escaped -replace '^([A-Za-z])%3A/', 'file:///$1:/' }
    return $escaped -replace '^//', 'file://'
}
