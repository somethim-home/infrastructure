// The landing page of the public Send page (share.html). The server never sees the part after #. So for a Send link
// (/#/send/<id>/<key>) this page opens /?send with the same fragment: send-filter answers / with the query `send` with
// the web vault's own page, which opens the Send (the web vault must stay at /). Else the page reads the link or code
// that the visitor pastes. ci/home-host.sh tests sendTarget with node.
"use strict";

const SEND_PREFIX = "#/send/";
const VAULT_PAGE = "/?send";
// A Send's access id and key: base64url, as the Bitwarden apps write them.
const SEND_CODE = /^[A-Za-z0-9_-]+\/[A-Za-z0-9_-]+$/;

// sendTarget(text): the web vault's address (/?send#/send/<code>) for a pasted Send link or code, or null.
function sendTarget(text) {
  let code = String(text).trim();
  const at = code.indexOf(SEND_PREFIX);
  if (at >= 0) {
    code = code.slice(at + SEND_PREFIX.length);
  } else if (code.startsWith("/send/")) {
    code = code.slice("/send/".length);
  }
  code = code.replace(/\/+$/, "");
  return SEND_CODE.test(code) ? VAULT_PAGE + SEND_PREFIX + code : null;
}

if (typeof document !== "undefined") {
  if (location.hash.startsWith(SEND_PREFIX)) {
    location.replace(VAULT_PAGE + location.hash);
  } else {
    const form = document.getElementById("open-form");
    const input = document.getElementById("send-code");
    const error = document.getElementById("send-error");
    form.addEventListener("submit", (event) => {
      event.preventDefault();
      const target = sendTarget(input.value);
      error.hidden = target !== null;
      if (target) location.assign(target);
    });
    input.addEventListener("input", () => { error.hidden = true; });
  }
}

if (typeof module !== "undefined") module.exports = { sendTarget };
