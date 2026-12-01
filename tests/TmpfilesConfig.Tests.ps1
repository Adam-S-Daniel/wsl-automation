#requires -Version 7.6

Describe 'WSL tmpfiles.d override for /tmp' {

    BeforeAll {
        $script:confPath = Join-Path $PSScriptRoot '..' 'config' 'wsl' 'tmpfiles.d' 'tmp.conf'
    }

    It 'ages /tmp without emptying it during boot' {
        $rules = @(Get-Content $script:confPath | Where-Object { $_ -match '^\s*[^#\s]' })

        $rules.Count | Should -Be 1
        $fields = -split $rules[0]
        $fields[0] | Should -BeExactly 'q' -Because 'D and R delete during boot and can stall it'
        $fields[1] | Should -BeExactly '/tmp'
        $fields[5] | Should -Match '^\d+d$' -Because 'without an age nothing is ever cleaned'
    }

    It 'has LF line endings, which systemd needs' {
        [System.IO.File]::ReadAllBytes($script:confPath) | Should -Not -Contain 13
    }
}
