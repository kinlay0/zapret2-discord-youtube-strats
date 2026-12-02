@echo off
chcp 65001 > nul
:: 65001 - UTF-8

cd /d "%~dp0"
call service.bat status_zapret
call service.bat check_updates
call service.bat load_game_filter
call service.bat load_youtube_ws
call service.bat load_user_lists
echo:

set "BIN=%~dp0bin\"
set "LISTS=..\lists\"
set "LUA=..\lua\"
cd /d "%BIN%"

start "zapret: %~n0" /min "%BIN%winws2.exe" --wf-tcp-empty=0 --ctrack-disable=0 ^
--wf-tcp-in=80,443,2053,2083,2087,2096,8443,%GameFilterTCP% --wf-udp-in=443,19294-19344,50000-50100,%GameFilterUDP% ^
--wf-tcp-out=80,443,2053,2083,2087,2096,8443,%GameFilterTCP% --wf-udp-out=443,19294-19344,50000-50100,%GameFilterUDP% %YoutubeWSOptions% ^

--lua-init=@"%LUA%zapret-lib.lua" ^
--lua-init=@"%LUA%zapret-antidpi.lua" ^
--lua-init=@"%LUA%zapret-auto.lua" ^
--lua-init=@"%LUA%blobs.lua" ^

%YoutubeWSProfile% ^
--name="domain quic" ^
--filter-udp=443 ^
--hostlist="%LISTS%list-general.txt" ^
--hostlist="%LISTS%list-general-user.txt" ^
--hostlist="%LISTS%list-google.txt" ^
--hostlist-exclude="%LISTS%list-exclude.txt" ^
--hostlist-exclude="%LISTS%list-exclude-user.txt" ^
--ipset-exclude="%LISTS%ipset-exclude.txt" ^
--ipset-exclude="%LISTS%ipset-exclude-user.txt" ^
--payload=quic_initial ^
--lua-desync=fake:blob=quic_steamcomm:repeats=6:ip_ttl=4 ^
--lua-desync=fake:blob=quic_rutube:repeats=4:ip_ttl=6 ^
--new ^

--name="discord voice" ^
--filter-udp=19294-19344,50000-50100 ^
--filter-l7=discord,stun ^
--payload=discord_ip_discovery,stun ^
--lua-desync=fake:blob=ACTIVE_DISCORD:repeats=6 ^
--new ^

--name="discord media" ^
--filter-tcp=2053,2083,2087,2096,8443 ^
--hostlist-domains=discord.media ^
--payload=all ^
--lua-desync=wsize:wsize=16:scale=6 ^
--lua-desync=wssize:wsize=2:scale=6:forced_cutoff=tls_client_hello,http_req ^
--payload=tls_client_hello ^
--lua-desync=tls_client_hello_clone:blob=ch_clone:fallback=tls_onetrust:sni_del:sni_first=max.ru:sni_snt_new=0 ^
--lua-desync=fake:blob=ch_clone:repeats=4:tcp_ts=-600000:tcp_md5:ip_ttl=5:ip6_ttl=5 ^
--lua-desync=fake:blob=tls_onetrust:tls_mod=rnd,dupsid,padencap:repeats=4:tcp_ts=-600000:tcp_md5:ip_ttl=5:ip6_ttl=5 ^
--lua-desync=multidisorder:pos=2,sniext+1,midsld ^
--new ^

--name="youtube" ^
--filter-tcp=443 ^
--hostlist="%LISTS%list-google.txt" ^
--payload=all ^
--lua-desync=wsize:wsize=16:scale=6 ^
--lua-desync=wssize:wsize=2:scale=6:forced_cutoff=tls_client_hello,http_req ^
--payload=tls_client_hello ^
--lua-desync=tls_client_hello_clone:blob=ch_clone:fallback=tls_google:sni_del:sni_first=www.google.com:sni_snt_new=0 ^
--lua-desync=fake:blob=ch_clone:repeats=4:tcp_ts=-600000:tcp_md5:ip_ttl=5:ip6_ttl=5:ip_id=zero ^
--lua-desync=fake:blob=tls_google:tls_mod=rnd,dupsid,padencap:repeats=4:tcp_ts=-600000:tcp_md5:ip_ttl=5:ip6_ttl=5:ip_id=zero ^
--lua-desync=multidisorder:pos=2,sniext+1,midsld:ip_id=zero ^
--new ^

--name="domain tls" ^
--filter-tcp=80,443 ^
--hostlist="%LISTS%list-general.txt" ^
--hostlist="%LISTS%list-general-user.txt" ^
--hostlist-exclude="%LISTS%list-exclude.txt" ^
--hostlist-exclude="%LISTS%list-exclude-user.txt" ^
--ipset-exclude="%LISTS%ipset-exclude.txt" ^
--ipset-exclude="%LISTS%ipset-exclude-user.txt" ^
--payload=all ^
--lua-desync=wsize:wsize=16:scale=6 ^
--lua-desync=wssize:wsize=2:scale=6:forced_cutoff=tls_client_hello,http_req ^
--payload=tls_client_hello ^
--lua-desync=tls_client_hello_clone:blob=ch_clone:fallback=tls_onetrust:sni_del:sni_first=max.ru:sni_snt_new=0 ^
--lua-desync=fake:blob=ch_clone:repeats=4:tcp_ts=-600000:tcp_md5:ip_ttl=5:ip6_ttl=5 ^
--lua-desync=fake:blob=tls_onetrust:tls_mod=rnd,dupsid,padencap:repeats=4:tcp_ts=-600000:tcp_md5:ip_ttl=5:ip6_ttl=5 ^
--lua-desync=multidisorder:pos=2,sniext+1,midsld ^
--payload=http_req ^
--lua-desync=http_domcase ^
--lua-desync=fake:blob=tls_5ka:repeats=4:tcp_ts=-600000:tcp_md5 ^
--lua-desync=multidisorder:pos=method+2,midsld ^
--new ^

--name="ip quic" ^
--filter-udp=443 ^
--ipset="%LISTS%ipset-all.txt" ^
--hostlist-exclude="%LISTS%list-exclude.txt" ^
--hostlist-exclude="%LISTS%list-exclude-user.txt" ^
--ipset-exclude="%LISTS%ipset-exclude.txt" ^
--ipset-exclude="%LISTS%ipset-exclude-user.txt" ^
--payload=quic_initial ^
--lua-desync=fake:blob=quic_steamcomm:repeats=6:ip_ttl=4 ^
--lua-desync=fake:blob=quic_rutube:repeats=4:ip_ttl=6 ^
--new ^

--name="ip tls" ^
--filter-tcp=80,443,8443 ^
--ipset="%LISTS%ipset-all.txt" ^
--hostlist-exclude="%LISTS%list-exclude.txt" ^
--hostlist-exclude="%LISTS%list-exclude-user.txt" ^
--ipset-exclude="%LISTS%ipset-exclude.txt" ^
--ipset-exclude="%LISTS%ipset-exclude-user.txt" ^
--payload=all ^
--lua-desync=wsize:wsize=16:scale=6 ^
--lua-desync=wssize:wsize=2:scale=6:forced_cutoff=tls_client_hello,http_req ^
--payload=tls_client_hello ^
--lua-desync=tls_client_hello_clone:blob=ch_clone:fallback=tls_onetrust:sni_del:sni_first=max.ru:sni_snt_new=0 ^
--lua-desync=fake:blob=ch_clone:repeats=4:tcp_ts=-600000:tcp_md5:ip_ttl=5:ip6_ttl=5 ^
--lua-desync=fake:blob=tls_onetrust:tls_mod=rnd,dupsid,padencap:repeats=4:tcp_ts=-600000:tcp_md5:ip_ttl=5:ip6_ttl=5 ^
--lua-desync=multidisorder:pos=2,sniext+1,midsld ^
--payload=http_req ^
--lua-desync=http_domcase ^
--lua-desync=fake:blob=tls_5ka:repeats=4:tcp_ts=-600000:tcp_md5 ^
--lua-desync=multidisorder:pos=method+2,midsld ^
--new ^

--name="gamefiltertcp" ^
--filter-tcp=%GameFilterTCP% ^
--ipset="%LISTS%ipset-all.txt" ^
--ipset-exclude="%LISTS%ipset-exclude.txt" ^
--ipset-exclude="%LISTS%ipset-exclude-user.txt" ^
--out-range=-n4 ^
--payload=all ^
--lua-desync=wsize:wsize=16:scale=6 ^
--lua-desync=wssize:wsize=2:scale=6:forced_cutoff=tls_client_hello,http_req,unknown ^
--payload=tls_client_hello,unknown ^
--lua-desync=fake:blob=tls_4pda:repeats=4:tcp_ts=-600000:tcp_md5:payload=tls_client_hello,unknown ^
--lua-desync=multidisorder:pos=2:payload=tls_client_hello,unknown ^
--new ^

--name="gamefilterudp" ^
--filter-udp=%GameFilterUDP% ^
--ipset="%LISTS%ipset-all.txt" ^
--ipset-exclude="%LISTS%ipset-exclude.txt" ^
--ipset-exclude="%LISTS%ipset-exclude-user.txt" ^
--out-range=-n3 ^
--payload=all ^
--lua-desync=fake:blob=ACTIVE_GAME:repeats=10:payload=all