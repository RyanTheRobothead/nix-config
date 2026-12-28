// Public DNS for every domain, applied to deSEC with DNSControl.
//
//   just dns-check     validate this file offline (no credentials)
//   just dns-preview   diff against deSEC (needs DESEC_TOKEN)
//   just dns-push      apply that diff
//
// Imported 2026-10-26 from Squarespace's DNS API, with TXT values checked
// against the live ns-cloud-*.googledomains.com servers. Differences from the
// Squarespace zones are forced by deSEC and marked "deSEC:" below.

var REG_NONE = NewRegistrar("none"); // Squarespace stays registrar until the Porkbun transfer
var DSP_DESEC = NewDnsProvider("desec");

// Cerberus (Linode). Phase 2 moves these names to SleeperService.
var CERBERUS = "23.239.27.17";

// SleeperService (Linode), Cerberus's replacement. Unlike Cerberus it has
// IPv6, so its names get both address families.
var SLEEPERSERVICE_V4 = "172.234.194.242";
var SLEEPERSERVICE_V6 = "2600:3c06::2000:a7ff:fe63:bba7";
function sleeperservice(name) {
  return [A(name, SLEEPERSERVICE_V4), AAAA(name, SLEEPERSERVICE_V6)];
}

// GitHub Pages apex addresses, from GitHub's custom-domain docs.
var GITHUB_PAGES = [
  A("@", "185.199.108.153"),
  A("@", "185.199.109.153"),
  A("@", "185.199.110.153"),
  A("@", "185.199.111.153"),
  AAAA("@", "2606:50c0:8000::153"),
  AAAA("@", "2606:50c0:8001::153"),
  AAAA("@", "2606:50c0:8002::153"),
  AAAA("@", "2606:50c0:8003::153"),
];

// Only Let's Encrypt may issue for these names. Every certificate in use is
// from it: SWAG, GitHub Pages and Squarespace's forwarding all use it. With
// no issuewild, the same rule covers wildcards.
var CAA_LETSENCRYPT_ONLY = CAA("@", "issue", "letsencrypt.org");

// ACME DNS-01 challenges (lego on SleeperService and Aegis, with the scoped
// tokens from dns/mk-tokens.sh) come and go outside this file. Without this,
// an apply during a renewal would delete the challenge, and a leftover one
// would fail the weekly drift check.
var IGNORE_ACME_CHALLENGES = IGNORE("_acme-challenge", "TXT");

// Squarespace's _domainconnect CNAME is dropped from every zone: it only
// serves Squarespace's own Domain Connect templates.

D("ryandlewis.dev", REG_NONE, DnsProvider(DSP_DESEC),
  DefaultTTL(3600),
  NAMESERVER_TTL(3600), // deSEC: its minimum, and what it sets on the apex NS
  CAA_LETSENCRYPT_ONLY,
  IGNORE_ACME_CHALLENGES,

  // Website: GitHub Pages. deSEC: no ALIAS records, so the apex carries
  // GitHub's published addresses instead of ALIAS ryantherobothead.github.io.
  GITHUB_PAGES,
  CNAME("www", "ryantherobothead.github.io."),

  // Services behind SWAG on Cerberus. The wildcard catches every other name.
  // Phase 2 flips these one by one, with DNS as the rollback, so all stay at
  // deSEC's 3600 minimum (immich and plex were 14400).
  A("*", CERBERUS),

  // SleeperService (Phase 1): the host itself, the nginx test page, and
  // Headscale's control server and ntfy. Explicit names win over the wildcard.
  sleeperservice("sleeperservice"),
  sleeperservice("test"),
  sleeperservice("hs"),
  sleeperservice("ntfy"),

  // Phase 2 batch 2: proxied to Aegis by nginx here instead of SWAG on
  // Cerberus. IPv4 only, as Cerberus served them, so the proxy host is the one
  // thing that changes; AAAA follows once IPv6 is proven from a client.
  // Rollback: point these back at CERBERUS (audiobookshelf: delete it, so the
  // wildcard catches it again).
  A("audiobookshelf", SLEEPERSERVICE_V4),
  A("foundry", SLEEPERSERVICE_V4),
  A("neofoundry", SLEEPERSERVICE_V4),

  // Phase 2 batch 3, first switch: the same for SWAG's media and office
  // names. jellyfin and collabora came through the wildcard and get their own
  // records. Rollback: point these back at CERBERUS (jellyfin and collabora:
  // delete them, so the wildcard catches them again).
  A("cloud", SLEEPERSERVICE_V4),
  A("collabora", SLEEPERSERVICE_V4),
  A("immich", SLEEPERSERVICE_V4),
  A("jellyfin", SLEEPERSERVICE_V4),
  A("plex", SLEEPERSERVICE_V4),
  A("request", SLEEPERSERVICE_V4),

  // Phase 2 batch 3, second switch, on its own test day: Vaultwarden.
  // Rollback: point it back at CERBERUS.
  A("warden", SLEEPERSERVICE_V4),

  // Proton Mail. mailsec is Proton's backup MX at 20, per its setup guides
  // (Squarespace had both at 10, which splits delivery between them).
  MX("@", 10, "mail.protonmail.ch."),
  MX("@", 20, "mailsec.protonmail.ch."),
  TXT("@", "protonmail-verification=79858b7fbd5a4ec5bf701b72e678d61283a55395"),
  TXT("@", "v=spf1 include:_spf.protonmail.ch mx ~all"),
  TXT("_dmarc", "v=DMARC1; p=quarantine"),
  CNAME("protonmail._domainkey", "protonmail.domainkey.dzsr6ovwfm52a3bcskiedtz7f3fo3sn6qbv2flcua7wb3witz6vla.domains.proton.ch."),
  CNAME("protonmail2._domainkey", "protonmail2.domainkey.dzsr6ovwfm52a3bcskiedtz7f3fo3sn6qbv2flcua7wb3witz6vla.domains.proton.ch."),
  CNAME("protonmail3._domainkey", "protonmail3.domainkey.dzsr6ovwfm52a3bcskiedtz7f3fo3sn6qbv2flcua7wb3witz6vla.domains.proton.ch."),

  // Amazon SES: custom MAIL FROM on mail., DKIM on the apex
  MX("mail", 10, "feedback-smtp.us-east-2.amazonses.com."),
  TXT("mail", "v=spf1 include:amazonses.com ~all"),
  CNAME("4cuerc6hx7bvcoxq5grrl6ckkk6smj7z._domainkey", "4cuerc6hx7bvcoxq5grrl6ckkk6smj7z.dkim.amazonses.com."),
  CNAME("6l6ktyphfqj35fg5xn6qvwpoeiefy76v._domainkey", "6l6ktyphfqj35fg5xn6qvwpoeiefy76v.dkim.amazonses.com."),
  CNAME("7fpvaqf4vyrk33rpm4mbg7a5ykr2gpuq._domainkey", "7fpvaqf4vyrk33rpm4mbg7a5ykr2gpuq.dkim.amazonses.com."),

  // Google site verification. deSEC: its minimum TTL is 3600 (was 300).
  CNAME("jjr4erbqmker", "gv-5j5vm46um2zkpo.dv.googlehosted.com."),
END);

// robothead.dev and luckierdodge.dev only redirect to ryandlewis.dev. At
// Squarespace that was its forwarding service (apex A to a Squarespace IP,
// www CNAME ext-sq.squarespace.com). deSEC has no forwarding, so both names
// point at the public proxy: SWAG on Cerberus serves the 301 from
// nginx/site-confs/redirect-domains.conf (added 2026-10-26). .dev is
// HSTS-preloaded, so at cutover, once these names resolve there, issue their
// own certificate as that file describes; until then it serves SWAG's
// ryandlewis.dev certificate as a placeholder.
function redirectToRyandlewis(verification) {
  return [
    A("@", CERBERUS),
    A("www", CERBERUS),
    verification,
  ];
}

// Both zones have DNSSEC on at Squarespace: remove their DS records there
// and wait out the TTL before switching nameservers.
D("robothead.dev", REG_NONE, DnsProvider(DSP_DESEC),
  DefaultTTL(3600),
  NAMESERVER_TTL(3600), // deSEC: its minimum, and what it sets on the apex NS
  CAA_LETSENCRYPT_ONLY,
  IGNORE_ACME_CHALLENGES,
  // www's DNS-01 challenge, pointed at the apex's: the ACME token may write
  // only _acme-challenge itself (dns/mk-tokens.sh), and lego follows CNAMEs
  CNAME("_acme-challenge.www", "_acme-challenge.robothead.dev."),
  redirectToRyandlewis(CNAME("ajd3tkfqnvi6", "gv-ftv4nyjx72binn.dv.googlehosted.com.")),
END);

D("luckierdodge.dev", REG_NONE, DnsProvider(DSP_DESEC),
  DefaultTTL(3600),
  NAMESERVER_TTL(3600), // deSEC: its minimum, and what it sets on the apex NS
  CAA_LETSENCRYPT_ONLY,
  IGNORE_ACME_CHALLENGES,
  // As for robothead.dev
  CNAME("_acme-challenge.www", "_acme-challenge.luckierdodge.dev."),
  redirectToRyandlewis(CNAME("7mlni7bg26nu", "gv-q37q45htgmei7g.dv.googlehosted.com.")),
END);
