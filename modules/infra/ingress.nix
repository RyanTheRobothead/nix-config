# Public ingress on SleeperService: nginx with Let's Encrypt certificates,
# replacing SWAG on Cerberus. Certificates use DNS-01 through deSEC with the
# acme-sleeperservice token (dns/mk-tokens.sh), which can only write
# _acme-challenge TXT records, so one wildcard covers every service name and
# keeps them out of certificate transparency logs.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  # Aegis's tailnet address, not its MagicDNS name: nginx resolves upstream
  # names when it loads its config, and this host resolves only through
  # MagicDNS, which isn't up early in boot. A failed load would take every
  # vhost here down with it. Headscale (Phase 2 batch 4) changes this address.
  aegis = "100.117.195.49";

  # A public name proxied to a service on Aegis over the tailnet, matching
  # what SWAG on Cerberus did for it (Phase 2): websockets, its upload limit,
  # SWAG's 240 s timeouts instead of the 60 s default, and rewriting absolute
  # http:// redirects to https:// (recommendedProxySettings turns that off).
  # Per-name differences, from SWAG's proxy-confs, go in the arguments.
  aegisVhost =
    {
      port,
      maxBodySize ? "0",
      scheme ? "http",
      serverConfig ? "",
      locationConfig ? "",
      locations ? { },
    }:
    {
      useACMEHost = "ryandlewis.dev";
      forceSSL = true;
      extraConfig =
        "client_max_body_size ${maxBodySize};"
        + lib.optionalString (serverConfig != "") "\n${serverConfig}";
      locations = {
        "/" = {
          proxyPass = "${scheme}://${aegis}:${toString port}";
          proxyWebsockets = true;
          extraConfig = ''
            proxy_connect_timeout 240s;
            proxy_send_timeout 240s;
            proxy_read_timeout 240s;
            proxy_redirect http:// $scheme://;
          ''
          + locationConfig;
        };
      }
      # Shallow: a caller's "/" would replace the default one whole
      // locations;
    };
  aegisProxy = port: maxBodySize: aegisVhost { inherit port maxBodySize; };

  # robothead.dev and luckierdodge.dev (and www) only redirect to
  # ryandlewis.dev, as SWAG's site-confs/redirect-domains.conf did: plain
  # HTTP straight to it, and HTTPS with their own certificate (.dev is
  # HSTS-preloaded, so they need one).
  redirectDomain = domain: {
    serverAliases = [ "www.${domain}" ];
    useACMEHost = domain;
    addSSL = true;
    locations."/".return = "301 https://ryandlewis.dev$request_uri";
  };
in
{
  sops.secrets.desec_token_acme_sleeperservice.sopsFile = ../../secrets/sleeperservice/desec.yaml;
  sops.templates."acme-desec-env".content = ''
    DESEC_TOKEN=${config.sops.placeholder.desec_token_acme_sleeperservice}
  '';

  security.acme = {
    acceptTerms = true;
    defaults = {
      dnsProvider = "desec";
      environmentFile = config.sops.templates."acme-desec-env".path;
      group = "nginx";
      # lego's check passes once the nameservers it asks have the challenge,
      # but deSEC's ns2 is anycast and its nodes lag ns1 by minutes, so Let's
      # Encrypt's vantage points could still miss it (seen on the first order:
      # the apex validated, the wildcard got "no TXT record"). Wait instead.
      extraLegoFlags = [
        "--dns.propagation.wait"
        "300s"
      ];
      # The wait replaces both propagation checks, and lego 5 rejects it
      # beside --dns.propagation.disable-rns, which NixOS passes while this
      # check is off (the default). lego 5.6's validation happens to skip
      # --dns, so this only keeps a fixed lego from failing every order.
      dnsRecursivePropagationCheck = true;
    };
    certs."ryandlewis.dev".extraDomainNames = [ "*.ryandlewis.dev" ];
    # DNS-01 like the rest, so these are valid before their DNS points here.
    # The token writes only _acme-challenge itself, so www's challenge is a
    # CNAME to the apex's (dns/dnsconfig.js). These two have their own Let's
    # Encrypt account, made when NixOS (before 26.11) ordered every certificate
    # of an account behind one "leader", so a failure here could have stopped
    # ryandlewis.dev's wildcard from renewing. The account came from keyType
    # then; since 26.11 it comes from accountKeyType (default ec256), so this
    # keeps them on their existing account.
    certs."robothead.dev" = {
      extraDomainNames = [ "www.robothead.dev" ];
      keyType = "ec384";
      accountKeyType = "ec384";
    };
    certs."luckierdodge.dev" = {
      extraDomainNames = [ "www.luckierdodge.dev" ];
      keyType = "ec384";
      accountKeyType = "ec384";
    };
  };

  services.nginx = {
    enable = true;
    recommendedTlsSettings = true;
    recommendedOptimisation = true;
    recommendedGzipSettings = true;
    recommendedProxySettings = true;

    # nginx's defaults (one worker, 512 connections, two per proxied request)
    # are too few once every household client's websockets and image grids
    # come through here (Phase 2 batch 3); SWAG ran a worker per core. Each
    # connection is a file, and systemd's default limit (1024) would cap
    # this quietly (nginx warns below the journal's error level). A worker per
    # core is services.nginx.workerProcesses's default ("auto") since 26.11,
    # and nginx refuses a second worker_processes.
    appendConfig = ''
      worker_rlimit_nofile 8192;
    '';
    eventsConfig = "worker_connections 4096;";

    # Jellyfin's LG TV app (webOS) needs this CORS origin; empty, nginx sends
    # no header at all (SWAG did the same with an `if` on the user agent)
    appendHttpConfig = ''
      map $http_user_agent $jellyfin_webos_origin {
        default "";
        ~Web0S "luna://com.webos.service.config";
      }
    '';

    # Names nothing here serves: close plain connections, and refuse TLS
    # handshakes rather than present a certificate for the wrong name
    virtualHosts."_" = {
      default = true;
      rejectSSL = true;
      locations."/".return = "444";
    };

    # Phase 1's check that ingress and the wildcard work end to end
    virtualHosts."test.ryandlewis.dev" = {
      useACMEHost = "ryandlewis.dev";
      forceSSL = true;
      root = pkgs.writeTextDir "index.html" ''
        <!doctype html>
        <title>SleeperService</title>
        <p>SleeperService ingress works.</p>
      '';
    };

    # Phase 2 batch 2: names that SWAG on Cerberus proxied to Aegis
    virtualHosts."foundry.ryandlewis.dev" = aegisProxy 30000 "300M";
    virtualHosts."neofoundry.ryandlewis.dev" = aegisProxy 30001 "300M";
    virtualHosts."audiobookshelf.ryandlewis.dev" = aegisProxy 13378 "0";

    # Phase 2 batch 3: the rest of SWAG's names. Settings per SWAG's
    # proxy-confs; their extra locations that only repeat "/" (immich's and
    # request's api, warden's admin, api and notifications/hub) aren't
    # needed, since "/" proxies websockets for every path. Ombi's swagger
    # rewrite applied only under an /ombi base path, which this isn't.
    virtualHosts."immich.ryandlewis.dev" = aegisProxy 2283 "0";
    virtualHosts."request.ryandlewis.dev" = aegisProxy 3579 "0";
    virtualHosts."collabora.ryandlewis.dev" = aegisProxy 9980 "0";
    virtualHosts."warden.ryandlewis.dev" = aegisProxy 28080 "128M";

    # Nextcloud serves HTTPS itself (a self-signed certificate, not
    # verified, as SWAG didn't). Unbuffered, for large downloads and sync.
    # Its own security headers pass through: SWAG hid them for copies its
    # ssl.conf never added, so they had gone missing.
    virtualHosts."cloud.ryandlewis.dev" = aegisVhost {
      port = 21443;
      scheme = "https";
      locationConfig = "proxy_buffering off;\n";
    };

    # Jellyfin: host networking on Aegis. Range requests pass through for
    # seeking; /metrics (Prometheus) isn't public, in any letter case, since
    # Jellyfin's routing ignores case.
    virtualHosts."jellyfin.ryandlewis.dev" = aegisVhost {
      port = 8096;
      locationConfig = ''
        add_header Access-Control-Allow-Origin $jellyfin_webos_origin always;
        proxy_set_header Range $http_range;
        proxy_set_header If-Range $http_if_range;
      '';
      locations."~* ^/metrics".return = "403";
    };

    # Plex: unbuffered streaming. Clients' X-Plex-* headers pass through as
    # nginx passes every request header (SWAG set each one to itself).
    # /library/streams/ goes without the client's headers and with nginx's
    # timeouts, as SWAG had it: Host is the upstream's, and setting it here
    # also drops the X-Forwarded-* headers set for the whole http block.
    virtualHosts."plex.ryandlewis.dev" = aegisVhost {
      port = 32400;
      serverConfig = "proxy_buffering off;";
      locations."/library/streams/" = {
        proxyPass = "http://${aegis}:32400";
        recommendedProxySettings = false;
        extraConfig = ''
          proxy_pass_request_headers off;
          proxy_set_header Host $proxy_host;
        '';
      };
    };

    virtualHosts."robothead.dev" = redirectDomain "robothead.dev";
    virtualHosts."luckierdodge.dev" = redirectDomain "luckierdodge.dev";
  };

  networking.firewall.allowedTCPPorts = [
    80
    443
  ];
}
