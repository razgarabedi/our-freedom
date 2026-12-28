@echo off
setlocal EnableExtensions
rem  Network test for a PC in Iran. Turn the VPN OFF, then double-click this file.
rem  It downloads small public test files (1 MB each) from well-known providers and notes how much arrives.
rem  It changes nothing on this PC. The result contains no names of ours and not the IP address of this PC
rem  (the addresses in it belong to the providers).
title Network test
set "OUT=%~dp0iran-nettest-result.txt"
set "TMPF=%TEMP%\%~n0-%RANDOM%.tmp"
where curl.exe >nul 2>nul || (echo This test needs Windows 10 or 11. & pause & exit /b 1)

echo.
echo  Network test. Please turn your VPN OFF now.
echo  It takes 1 to 7 minutes and uses up to 30 MB. Do not use the internet for other things meanwhile.
echo.
set "NET=not given"
set /p "NET= Which network is this? (for example MCI, Irancell, or the name of the home internet): "
echo.
> "%OUT%" echo Network test
setlocal EnableDelayedExpansion
>>"%OUT%" echo Network: !NET!
endlocal
>>"%OUT%" echo Time:    %DATE% %TIME%
>>"%OUT%" echo.

rem  Part 1: Fastly's shared addresses, each with a visible name. That is how our Fastly entries connect.
rem  The file belongs to a public website on the same addresses. -k because the name is not the one in the certificate.
call :say "Part 1: Fastly addresses with a visible name"
call :say "Way                    arrived    of      seconds  verdict"
call :say "---------------------  ---------  ------  -------  -------"
for %%n in (deb.debian.org homebay.com www.python.org) do for %%i in (199.232.239.161 151.101.2.79 151.101.66.79 199.232.2.79) do call :f %%n %%i
call :say " "
call :say "Part 2: other providers"
call :say "Provider               arrived    of      seconds  verdict"
call :say "---------------------  ---------  ------  -------  -------"
call :t "CloudFront own name  "  900 "https://d2908q01vomqb2.cloudfront.net/5b384ce32d8cdef02bc3a139d4cac0a22bb029e8/2026/11/23/GTA-VI-CloudFront-thumbnail-1024x512.png"
call :t "Iran: aparat.com     "  250 "https://www.aparat.com/"
call :t "Cloudflare           " 1000 "https://speed.cloudflare.com/__down?bytes=1000000"
call :t "Fastly               " 1000 "https://deb.debian.org/debian/ls-lR.gz"
call :t "Amazon CloudFront    " 1000 "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip"
call :t "Gcore                "  800 "https://gcore.com/"
call :t "CDN77                "  140 "https://www.cdn77.com/"
call :t "Google download      " 1000 "https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb"
call :t "Google Cloud         " 1000 "https://storage.googleapis.com/chrome-for-testing-public/131.0.6778.85/linux64/chromedriver-linux64.zip"
call :t "Microsoft Azure      " 1000 "https://azcliprod.blob.core.windows.net/msi/azure-cli-2.60.0.msi"
call :t "Amazon Frankfurt     " 1000 "https://s3.eu-central-1.amazonaws.com/amazoncloudwatch-agent-eu-central-1/ubuntu/amd64/latest/amazon-cloudwatch-agent.deb"
call :t "Hetzner Germany      " 1000 "https://fsn1-speed.hetzner.com/100MB.bin"
call :t "Hetzner Finland      " 1000 "https://hel1-speed.hetzner.com/100MB.bin"
call :t "OVH France           " 1000 "https://proof.ovh.net/files/1Mb.dat"
call :t "Vultr Germany        " 1000 "https://fra-de-ping.vultr.com/vultr.com.100MB.bin"
call :t "Vultr Sweden         " 1000 "https://sto-se-ping.vultr.com/vultr.com.100MB.bin"
call :t "Leaseweb Germany     " 1000 "https://mirror.de.leaseweb.net/debian/ls-lR.gz"
call :t "Scaleway France      " 1000 "https://scaleway.testdebit.info/1M.iso"
call :t "NetCologne Germany   " 1000 "https://mirror.netcologne.de/debian/ls-lR.gz"
call :t "Alwyzon Austria      " 1000 "https://mirror.alwyzon.net/debian/ls-lR.gz"
call :t "Turkey (http)        " 1000 "http://ftp.linux.org.tr/debian/ls-lR.gz"
call :t "Armenia (http)       " 1000 "http://mirrors.asnet.am/debian/ls-lR.gz"

rem  Six Cloudflare connections at the same time: is each connection slowed down, or the whole line?
set "U=https://speed.cloudflare.com/__down?bytes=1000000"
set /a SUM=0
curl.exe -Z -s --http1.1 --ssl-no-revoke --connect-timeout 8 --max-time 15 -w "%%{size_download}\n" -o NUL "%U%" -o NUL "%U%" -o NUL "%U%" -o NUL "%U%" -o NUL "%U%" -o NUL "%U%" >"%TMPF%" 2>nul
for /f "usebackq tokens=1 delims=." %%a in ("%TMPF%") do set /a SUM+=%%a/1000
call :say " "
call :say "Cloudflare, 6 connections at the same time: %SUM% KB of 6000 KB in up to 15 seconds"
del "%TMPF%" >nul 2>nul
echo.
echo  Finished. Please send this file back:
echo  %OUT%
echo.
if not defined NT_QUIET (start "" notepad.exe "%OUT%" & pause)
exit /b 0

:f
rem  %1 visible name   %2 Fastly address
<nul set /p "=testing Fastly %2 as %1  "
curl.exe -s -k --ssl-no-revoke --resolve %1:443:%2 -H "Host: media.global.ssl.fastly.net" --connect-timeout 8 --max-time 15 --speed-limit 500 --speed-time 6 -o NUL -w "%%{http_code}|%%{size_download}|%%{time_total}|%%{remote_ip}" "https://%1/" >"%TMPF%" 2>nul
set "RC=%ERRORLEVEL%"
set "NAME=%1                     "
call :r "%NAME:~0,21%" 136
exit /b 0

:t
rem  %1 name   %2 expected size in KB   %3 address
<nul set /p "=testing %~1  "
curl.exe -s -L --ssl-no-revoke -r 0-999999 --connect-timeout 8 --max-time 15 --speed-limit 500 --speed-time 6 -o NUL -w "%%{http_code}|%%{size_download}|%%{time_total}|%%{remote_ip}" %3 >"%TMPF%" 2>nul
set "RC=%ERRORLEVEL%"
call :r %1 %2
exit /b 0

:r
rem  %1 name   %2 expected size in KB   reads curl's numbers from the file and writes one line
set "CODE=000" & set "SIZE=0" & set "SEC=0" & set "DEC=0"
for /f "usebackq tokens=1-4 delims=|.," %%a in ("%TMPF%") do (set "CODE=%%a" & set "SIZE=%%b" & set "SEC=%%c" & set "DEC=%%d")
set "IP="
for /f "usebackq tokens=4 delims=|" %%a in ("%TMPF%") do set "IP=%%a"
set /a KB=SIZE/1000
set /a MIN=%2*9/10
rem  curl's code 28 means: nothing more arrived for 6 seconds, or the 15 seconds are over
set "V=BROKEN OFF"
if "%RC%"=="28" set "V=STOPPED"
if "%RC%"=="28" if %SEC% GEQ 14 set "V=too slow"
if %KB% GEQ %MIN% set "V=ok"
if %KB% GEQ %MIN% if %SEC% GEQ 8 set "V=slow"
if "%CODE%"=="000" set "V=NO CONNECTION"
if "%CODE:~0,1%"=="4" set "V=refused (error %CODE%)"
if "%CODE:~0,1%"=="5" set "V=refused (error %CODE%)"
set "P1=%KB% KB            "
set "P2=%2        "
set "P3=%SEC%.%DEC:~0,1%          "
set "P4=%V%                    "
echo %V%
>>"%OUT%" echo %~1  %P1:~0,9%  %P2:~0,6%  %P3:~0,7%  %P4:~0,20%  %IP%
exit /b 0

:say
echo.%~1
>>"%OUT%" echo.%~1
exit /b 0
