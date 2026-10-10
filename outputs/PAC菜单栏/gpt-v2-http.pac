// GPT PAC v2. Unmatched destinations always use DIRECT.
// Expanded list includes shared service domains used by GPT.
// Source: https://help.openai.com/en/articles/9247338-network-recommendations-for-chatgpt-errors-on-web-and-apps
// No DNS lookup, IP-based routing, or direct fallback for matched GPT hosts.
function FindProxyForURL(url, host) {
  host = String(host).toLowerCase();
  if (host.charAt(host.length - 1) === '.') host = host.slice(0, -1);
  var suffixes = ["openai.com", "chatgpt.com", "oaistatic.com", "oaiusercontent.com", "oaistatsig.com", "ct.sendgrid.net", "intercom.io", "intercomcdn.com"];
  var exact = ["cdn.openaimerge.com", "cdn.workos.com", "challenges.cloudflare.com", "forwarder.workos.com", "images.workoscdn.com", "setup.workos.com", "workos.imgix.net", "humb.apple.com", "js.stripe.com", "o207216.ingest.sentry.io", "o33249.ingest.sentry.io", "rum.browser-intake-datadoghq.com"];
  for (var i = 0; i < suffixes.length; i++) {
    var suffix = suffixes[i];
    if (host === suffix || host.slice(-(suffix.length + 1)) === '.' + suffix)
      return 'PROXY 127.0.0.1:7892';
  }
  for (var j = 0; j < exact.length; j++)
    if (host === exact[j]) return 'PROXY 127.0.0.1:7892';
  return 'DIRECT';
}
