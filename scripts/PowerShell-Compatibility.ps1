function Get-AegisPlatform {
    # Check the Windows API available on .NET Framework before using RuntimeInformation on Unix.
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) { return 'Windows' }
    if ([Runtime.InteropServices.RuntimeInformation]::IsOSPlatform([Runtime.InteropServices.OSPlatform]::OSX)) {
        return 'macOS'
    }
    if ([Runtime.InteropServices.RuntimeInformation]::IsOSPlatform([Runtime.InteropServices.OSPlatform]::Linux)) {
        return 'Linux'
    }
    throw "Unsupported deployment platform: $([Environment]::OSVersion)"
}

function Get-AegisDefaultProjectsRoot {
    if ((Get-AegisPlatform) -eq 'Windows') { return 'D:\Projects' }
    return Join-Path $HOME 'Projects'
}
