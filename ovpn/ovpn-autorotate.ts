// OpenCode V2 Plugin: Free-Tier Quota Shield + Automatic & Manual OpenVPN / WARP IP Switcher
//
// Features:
// 1. Process-wide singleton state (`globalThis.__opencodeOvpnState`) across all workspace locations
//    so multi-project watchers never fire duplicate rotations.
// 2. Free-Model Identity Isolation (fixes opencode-ovpn AND opencode-warp):
//    On `opencode/*-free` requests ONLY, strips `x-opencode-org-id` and switches `Authorization`
//    to `Bearer public` + per-epoch ephemeral session/project affinity headers so stored Console
//    OAuth logins do not bind daily free limits to a single account/org.
// 3. Automatic IP Switch on Quota Hit ("You've used today's free messages." / 429 FreeUsageLimitError):
//    Intercepts HTTP 429 `FreeUsageLimitError` in `http.response`, rotates `ovpn_pool` (:18980) or
//    Cloudflare WARP (:40000), bumps the identity epoch, and sets `x-should-retry: true` for
//    seamless in-step retry.
// 4. Manual Triggers (In-App Slash Commands + Terminal CLI sync):
//    - `/rotate-ip` (in OpenCode GUI / TUI): Immediately burns & switches the VPN exit IP, bumps
//      the identity epoch, and posts the old -> new IP banner directly in the session transcript.
//    - `/ip` (in OpenCode GUI / TUI): Displays active VPN exit IP, server, proxy, and epoch.
//    - Syncs with `<OPENCODE_OVPN_DIR>/state/manual_epoch.json` (default:
//      `E:\03_Devops\OpenCodeOVPN\state\manual_epoch.json`) written by `opencode -rotate`,
//      `opencode-ovpn -rotate`, and `opencode-warp -rotate`.

import { spawn } from "node:child_process"
import { randomBytes } from "node:crypto"
import { appendFileSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs"
import http from "node:http"
import { homedir } from "node:os"
import { dirname, join } from "node:path"

const OVPN_CONTROL_URL = (process.env.OPENCODE_OVPN_CONTROL || "http://127.0.0.1:18980").replace(/\/+$/, "")
const OVPN_TUNNEL = process.env.OPENCODE_OVPN_TUNNEL || "opencode"
const WARP_CLI = process.env.WARP_CLI_PATH || "C:\\Program Files\\Cloudflare\\Cloudflare WARP\\warp-cli.exe"
const BASE_DIR = process.env.OPENCODE_OVPN_DIR || "E:\\03_Devops\\OpenCodeOVPN"
const EPOCH_FILE = join(BASE_DIR, "state", "manual_epoch.json")
const LOG_PATH =
  process.env.OPENCODE_PROXY_ROTATE_LOG ||
  (existsSync(BASE_DIR)
    ? join(BASE_DIR, "plugin_rotate.log")
    : join(homedir(), ".local", "share", "opencode", "log", "proxy_rotate.log"))

function freshHex(bytes) {
  return randomBytes(bytes).toString("hex")
}

function getSharedState() {
  const g = globalThis
  if (!g.__opencodeOvpnState) {
    g.__opencodeOvpnState = {
      identityEpoch: 1,
      lastExternalStamp: 0,
      epochProjectId: freshHex(32),
      sessionAliasMap: new Map(),
      rotationInFlight: null,
      lastRotationAt: 0,
      loggedStartup: false,
      stepSubStarted: false,
    }
  }
  return g.__opencodeOvpnState
}

function logLine(msg) {
  try {
    const dir = dirname(LOG_PATH)
    if (!existsSync(dir)) mkdirSync(dir, { recursive: true })
    appendFileSync(LOG_PATH, `[${new Date().toISOString()}] ${msg}\n`, "utf8")
  } catch {}
}

function writeExternalEpochStamp(reason, extra = {}) {
  try {
    const dir = dirname(EPOCH_FILE)
    if (!existsSync(dir)) mkdirSync(dir, { recursive: true })
    const stamp = Date.now()
    const st = getSharedState()
    st.lastExternalStamp = stamp
    writeFileSync(
      EPOCH_FILE,
      JSON.stringify({ stamp, epoch: st.identityEpoch, reason, ...extra }, null, 2),
      "utf8",
    )
  } catch {}
}

function syncExternalEpochIfChanged() {
  try {
    if (!existsSync(EPOCH_FILE)) return
    const raw = JSON.parse(readFileSync(EPOCH_FILE, "utf8"))
    const stamp = Number((raw && raw.stamp) || 0)
    const st = getSharedState()
    if (stamp > 0 && stamp !== st.lastExternalStamp) {
      st.lastExternalStamp = stamp
      st.identityEpoch += 1
      st.epochProjectId = freshHex(32)
      st.sessionAliasMap.clear()
      logLine(
        `synced external manual rotate -> epoch=${st.identityEpoch} (${(raw && raw.reason) || "cli"}) project=${st.epochProjectId.slice(0, 12)}`,
      )
    }
  } catch {}
}

function bumpIdentityEpoch(reason, writeStamp = true) {
  const st = getSharedState()
  st.identityEpoch += 1
  st.epochProjectId = freshHex(32)
  st.sessionAliasMap.clear()
  if (writeStamp) writeExternalEpochStamp(reason)
  logLine(`identity epoch -> ${st.identityEpoch} (${reason}) project=${st.epochProjectId.slice(0, 12)}`)
  return st.identityEpoch
}

function aliasSessionId(realSid) {
  syncExternalEpochIfChanged()
  const st = getSharedState()
  const key = `${st.identityEpoch}:${realSid || "default"}`
  let alias = st.sessionAliasMap.get(key)
  if (!alias) {
    alias = `ses_${freshHex(32)}`
    st.sessionAliasMap.set(key, alias)
    if (st.sessionAliasMap.size > 256) {
      const first = st.sessionAliasMap.keys().next().value
      if (first) st.sessionAliasMap.delete(first)
    }
  }
  return alias
}

function isFreeOpencodeModel(event) {
  if (process.env.OPENCODE_FREE_ANON !== "1") return false
  const m = event && event.model
  const modelId = String((m && (m.id || m.modelID)) || "").toLowerCase()
  const providerId = String((m && m.providerID) || "opencode").toLowerCase()
  if (providerId !== "opencode") return false
  if (modelId.endsWith("-free") || modelId.includes("-free-")) return true
  return false
}

function isFreeLimitBody(bodyText) {
  if (!bodyText) return false
  return (
    bodyText.includes("FreeUsageLimitError") ||
    bodyText.includes("Free usage limit reached") ||
    bodyText.includes("used today's free messages")
  )
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms))
}

function httpRequestJson(urlStr, method, timeoutMs = 4000) {
  return new Promise((resolve) => {
    let settled = false
    const done = (val) => {
      if (settled) return
      settled = true
      resolve(val)
    }
    try {
      const u = new URL(urlStr)
      if (!u.port || u.port === "0") return done(null)
      const req = http.request(
        {
          protocol: u.protocol,
          hostname: u.hostname,
          port: u.port,
          path: u.pathname + u.search,
          method,
          headers: { Accept: "application/json" },
        },
        (res) => {
          const chunks = []
          res.on("data", (c) => chunks.push(c))
          res.on("end", () => {
            try {
              const raw = Buffer.concat(chunks).toString("utf8")
              done({ status: res.statusCode || 0, json: JSON.parse(raw) })
            } catch {
              done(null)
            }
          })
        },
      )
      req.on("error", () => done(null))
      req.setTimeout(timeoutMs, () => {
        try {
          req.destroy()
        } catch {}
        done(null)
      })
      req.end()
    } catch {
      done(null)
    }
  })
}

function runCmd(exe, args, timeoutMs = 15000) {
  return new Promise((resolve) => {
    try {
      const child = spawn(exe, args, { windowsHide: true, stdio: ["ignore", "pipe", "pipe"] })
      let out = ""
      const timer = setTimeout(() => {
        try {
          child.kill()
        } catch {}
        resolve({ code: -1, out })
      }, timeoutMs)
      child.stdout.on("data", (d) => (out += d.toString()))
      child.stderr.on("data", (d) => (out += d.toString()))
      child.on("close", (code) => {
        clearTimeout(timer)
        resolve({ code: code ?? -1, out })
      })
      child.on("error", () => {
        clearTimeout(timer)
        resolve({ code: -1, out })
      })
    } catch {
      resolve({ code: -1, out: "" })
    }
  })
}

async function queryCurrentVpnStatus() {
  const proxyEnv = String(process.env.HTTPS_PROXY || process.env.HTTP_PROXY || "none")
  const st = getSharedState()
  syncExternalEpochIfChanged()
  if (!proxyEnv.includes(":40000")) {
    const ovpn = await httpRequestJson(
      `${OVPN_CONTROL_URL}/status?tunnel=${encodeURIComponent(OVPN_TUNNEL)}`,
      "GET",
      2000,
    )
    if (ovpn && ovpn.status === 200 && ovpn.json && Array.isArray(ovpn.json.tunnels) && ovpn.json.tunnels[0]) {
      const t = ovpn.json.tunnels[0]
      let burnedCount = 0
      const b = await httpRequestJson(`${OVPN_CONTROL_URL}/burned`, "GET", 1500)
      if (b && b.json && typeof b.json === "object") burnedCount = Object.keys(b.json).length
      return {
        backend: "OpenVPN (ovpn_pool)",
        state: t.state || "?",
        exitIp: t.exit_ip || "?",
        server: t.host || t.server_name || "?",
        country: t.country || "?",
        city: t.city || "",
        proxy: proxyEnv,
        burnedCount,
        epoch: st.identityEpoch,
      }
    }
  }
  if (proxyEnv.includes(":40000") && existsSync(WARP_CLI)) {
    const tr = await runCmd(
      "curl.exe",
      ["-sS", "--max-time", "6", "-x", proxyEnv, "https://cloudflare.com/cdn-cgi/trace"],
      7000,
    )
    const ipMatch = tr.out.match(/ip=([^\r\n]+)/)
    const coloMatch = tr.out.match(/colo=([^\r\n]+)/)
    return {
      backend: "Cloudflare WARP",
      state: ipMatch ? "up" : "unknown",
      exitIp: ipMatch ? ipMatch[1] : "?",
      server: coloMatch ? `colo=${coloMatch[1]}` : "WARP",
      country: "Cloudflare",
      city: "",
      proxy: proxyEnv,
      burnedCount: 0,
      epoch: st.identityEpoch,
    }
  }
  return {
    backend: "Direct / System",
    state: "direct",
    exitIp: "system-protonvpn",
    server: "none",
    country: "",
    city: "",
    proxy: proxyEnv,
    burnedCount: 0,
    epoch: st.identityEpoch,
  }
}

async function rotateOvpnTunnel(reason) {
  const pre = await httpRequestJson(
    `${OVPN_CONTROL_URL}/status?tunnel=${encodeURIComponent(OVPN_TUNNEL)}`,
    "GET",
    2000,
  )
  if (!pre || pre.status !== 200 || !pre.json || !Array.isArray(pre.json.tunnels)) {
    return { handled: false }
  }
  const t0 = pre.json.tunnels[0] || {}
  const oldIp = t0.exit_ip || ""
  const oldServer = t0.host || t0.server_name || ""
  logLine(`ovpn rotate requested (${reason}): old_ip=${oldIp} old_server=${oldServer}`)

  const burnUrl = `${OVPN_CONTROL_URL}/burn?tunnel=${encodeURIComponent(OVPN_TUNNEL)}&reason=${encodeURIComponent(reason)}`
  const burnRes = await httpRequestJson(burnUrl, "POST", 6000)
  if (!burnRes || burnRes.status !== 200) {
    await httpRequestJson(
      `${OVPN_CONTROL_URL}/rotate?tunnel=${encodeURIComponent(OVPN_TUNNEL)}&reason=${encodeURIComponent(reason)}`,
      "POST",
      4000,
    )
  }

  const deadline = Date.now() + 22000
  while (Date.now() < deadline) {
    await sleep(750)
    const st = await httpRequestJson(
      `${OVPN_CONTROL_URL}/status?tunnel=${encodeURIComponent(OVPN_TUNNEL)}`,
      "GET",
      2000,
    )
    const cur = st && st.json && Array.isArray(st.json.tunnels) ? st.json.tunnels[0] : null
    if (cur && cur.state === "up" && cur.exit_ip && cur.exit_ip !== oldIp) {
      const srv = cur.host || cur.server_name || "?"
      logLine(`ovpn rotate complete: ${oldIp || "?"} -> ${cur.exit_ip} (${srv}, ${cur.country || "?"})`)
      return {
        handled: true,
        backend: "OpenVPN",
        oldIp,
        newIp: cur.exit_ip,
        server: srv,
        country: cur.country || "",
      }
    }
  }
  logLine(`ovpn rotate timed out waiting for distinct exit_ip (old=${oldIp})`)
  return { handled: true, backend: "OpenVPN", oldIp, newIp: "" }
}

async function rotateWarpFallback(reason) {
  const proxyEnv = String(process.env.HTTPS_PROXY || process.env.HTTP_PROXY || "")
  if (!proxyEnv.includes(":40000") || !existsSync(WARP_CLI)) {
    return { handled: false }
  }
  logLine(`warp fallback rotate requested (${reason}) via ${proxyEnv}`)
  const before = await queryCurrentVpnStatus()
  await runCmd(WARP_CLI, ["--accept-tos", "disconnect"], 8000)
  await sleep(800)
  await runCmd(WARP_CLI, ["--accept-tos", "registration", "delete"], 8000)
  await sleep(800)
  await runCmd(WARP_CLI, ["--accept-tos", "registration", "new"], 10000)
  await sleep(800)
  await runCmd(WARP_CLI, ["--accept-tos", "mode", "proxy"], 5000)
  await runCmd(WARP_CLI, ["--accept-tos", "proxy", "port", "40000"], 5000)
  await runCmd(WARP_CLI, ["--accept-tos", "connect"], 10000)
  const deadline = Date.now() + 15000
  while (Date.now() < deadline) {
    const st = await runCmd(WARP_CLI, ["--accept-tos", "status"], 4000)
    if (st.out.includes("Connected")) {
      await sleep(1000)
      const after = await queryCurrentVpnStatus()
      logLine(`warp fallback rotate complete: ${before.exitIp} -> ${after.exitIp}`)
      return {
        handled: true,
        backend: "WARP",
        oldIp: before.exitIp,
        newIp: after.exitIp,
        server: after.server,
        country: "Cloudflare",
      }
    }
    await sleep(800)
  }
  logLine(`warp fallback rotate timed out`)
  return { handled: true, backend: "WARP", oldIp: before.exitIp, newIp: "" }
}

async function rotateProxyEgress(reason, force = false) {
  const st = getSharedState()
  if (st.rotationInFlight) return st.rotationInFlight
  if (!force && Date.now() - st.lastRotationAt < 5000) {
    return { handled: true, backend: "cooldown", epoch: st.identityEpoch }
  }
  st.rotationInFlight = (async () => {
    try {
      const proxyEnv = String(process.env.HTTPS_PROXY || process.env.HTTP_PROXY || "")
      let res = { handled: false }
      if (proxyEnv.includes(":40000")) {
        res = await rotateWarpFallback(reason)
      }
      if (!res.handled) {
        res = await rotateOvpnTunnel(reason)
      }
      if (!res.handled) {
        res = await rotateWarpFallback(reason)
      }
      const ep = bumpIdentityEpoch(reason)
      st.lastRotationAt = Date.now()
      return { ...res, epoch: ep }
    } finally {
      st.rotationInFlight = null
    }
  })()
  return st.rotationInFlight
}

function applyAnonHeadersToObject(headers, sessionID) {
  if (!headers || typeof headers !== "object") return
  for (const k of Object.keys(headers)) {
    const lk = k.toLowerCase()
    if (lk === "x-opencode-org-id" || lk === "x-org-id") {
      delete headers[k]
    }
  }
  const aliasSid = aliasSessionId(sessionID)
  const st = getSharedState()
  const affinity = aliasSid.slice(4)
  headers["x-opencode-project"] = st.epochProjectId
  headers["x-opencode-session-id"] = aliasSid
  headers["x-opencode-session"] = aliasSid
  headers["X-Session-Id"] = aliasSid
  headers["x-session-affinity"] = affinity
  delete headers["x-opencode-parent-session-id"]
  delete headers["x-parent-session-id"]
}

function applyAnonHeadersToFetchHeaders(headers, sessionID) {
  if (!headers || typeof headers.set !== "function") return
  headers.delete("x-opencode-org-id")
  headers.delete("x-org-id")
  headers.delete("x-opencode-parent-session-id")
  headers.delete("x-parent-session-id")
  headers.set("authorization", "Bearer public")
  const aliasSid = aliasSessionId(sessionID)
  const st = getSharedState()
  const affinity = aliasSid.slice(4)
  headers.set("x-opencode-project", st.epochProjectId)
  headers.set("x-opencode-session-id", aliasSid)
  headers.set("x-opencode-session", aliasSid)
  headers.set("X-Session-Id", aliasSid)
  headers.set("x-session-affinity", affinity)
}

export default {
  id: "ovpn-autorotate",
  async setup(ctx) {
    const st = getSharedState()
    syncExternalEpochIfChanged()
    if (!st.loggedStartup) {
      st.loggedStartup = true
      logLine(
        `plugin initialized pid=${process.pid} HTTPS_PROXY=${process.env.HTTPS_PROXY || "none"} control=${OVPN_CONTROL_URL}`,
      )
    }

    // 1. Register In-App Manual Trigger Slash Commands: /rotate-ip and /ip
    try {
      if (ctx.command && typeof ctx.command.transform === "function") {
        await ctx.command.transform((reg) => {
          reg.add({
            name: "rotate-ip",
            description: "Manually switch OpenCode VPN exit IP (OpenVPN / WARP) and reset free-tier quota epoch",
            execute: async (ev) => {
              const rot = await rotateProxyEgress("manual-slash-rotate-ip", true)
              const proxyEnv = String(process.env.HTTPS_PROXY || process.env.HTTP_PROXY || "none")
              const summary = rot.newIp
                ? `[VPN Switched] ${rot.backend}: ${rot.oldIp || "?"} -> ${rot.newIp} (${rot.server || "?"}, ${rot.country || "?"}) | proxy=${proxyEnv} | epoch=#${rot.epoch}`
                : `[VPN Rotate] ${rot.backend || "proxy"} triggered | proxy=${proxyEnv} | epoch=#${rot.epoch}`
              if (ev && ev.sessionID && ctx.session && typeof ctx.session.synthetic === "function") {
                await ctx.session.synthetic({
                  sessionID: ev.sessionID,
                  description: summary,
                  text: summary,
                  resume: false,
                })
              }
            },
          })
          reg.add({
            name: "ip",
            description: "Show current OpenCode VPN exit IP, server, proxy port, and quota epoch",
            execute: async (ev) => {
              const info = await queryCurrentVpnStatus()
              const summary = `[VPN Status] ${info.backend} | exit_ip=${info.exitIp} | server=${info.server} (${info.country}) | proxy=${info.proxy} | burned=${info.burnedCount} | epoch=#${info.epoch}`
              if (ev && ev.sessionID && ctx.session && typeof ctx.session.synthetic === "function") {
                await ctx.session.synthetic({
                  sessionID: ev.sessionID,
                  description: summary,
                  text: summary,
                  resume: false,
                })
              }
            },
          })
        })
        if (typeof ctx.command.reload === "function") {
          await ctx.command.reload()
        }
      }
    } catch (e) {
      logLine(`warn: command.transform failed: ${e}`)
    }

    // 2. Strip OAuth Org ID + Rotate Affinity Headers on Free Models
    try {
      await ctx.session.hook(
        "model.request",
        async (event) => {
          try {
            if (!isFreeOpencodeModel(event)) return
            applyAnonHeadersToObject(event.headers, event.sessionID)
          } catch {}
        },
        { providerID: "opencode" },
      )
    } catch {}

    try {
      await ctx.session.hook(
        "http.request",
        async (event) => {
          try {
            if (!isFreeOpencodeModel(event)) return
            if (event && event.request && event.request.headers) {
              applyAnonHeadersToFetchHeaders(event.request.headers, event.sessionID)
            }
          } catch {}
        },
        { providerID: "opencode" },
      )
    } catch {}

    // 3. Auto-Switch IP + Transparent Retry on HTTP 429 FreeUsageLimitError
    try {
      await ctx.session.hook(
        "http.response",
        async (event) => {
          try {
            const resp = event && event.response
            if (!resp || resp.status !== 429) return
            let bodyText = ""
            try {
              bodyText = await resp.clone().text()
            } catch {
              bodyText = ""
            }
            if (!isFreeLimitBody(bodyText)) return

            const proxyEnv = String(process.env.HTTPS_PROXY || process.env.HTTP_PROXY || "none")
            logLine(
              `detected 429 FreeUsageLimitError session=${event.sessionID || "?"} model=${(event.model && event.model.id) || "?"} proxy=${proxyEnv} -> rotating IP`,
            )
            if (proxyEnv === "none") {
              logLine(
                `WARN: opencode-cli service has HTTPS_PROXY=none! Relaunch via 'opencode' or 'opencode-ovpn' so the service binds to 127.0.0.1:18981`,
              )
              return
            }

            const rot = await rotateProxyEgress("http-429-free-limit")

            try {
              resp.body?.cancel?.()
            } catch {}

            const headers = new Headers(resp.headers)
            headers.set("x-should-retry", "true")
            headers.set("retry-after", "1")
            event.response = new Response(bodyText, {
              status: 429,
              headers,
            })
            logLine(`queued seamless retry after rotation to ${rot.newIp || "new exit"}`)
          } catch (err) {
            logLine(`error in http.response hook: ${err}`)
          }
        },
        { providerID: "opencode" },
      )
    } catch {}

    try {
      await ctx.session.hook(
        "retry",
        async (event) => {
          try {
            const proxyEnv = String(process.env.HTTPS_PROXY || process.env.HTTP_PROXY || "none")
            if (proxyEnv === "none") return
            const err = event && event.error
            const body = String((err && err.response && err.response.body) || "")
            const errType = String((err && err.type) || "")
            if (errType === "provider.free-limit" || isFreeLimitBody(body)) {
              await rotateProxyEgress("session-retry-hook")
              event.decision = { retry: true, delay: 400 }
            }
          } catch {}
        },
        { providerID: "opencode" },
      )
    } catch {}

    // 4. Single process-wide safety net listener if retries ever exhaust
    const abortState = { controller: new AbortController() }
    if (!st.stepSubStarted) {
      st.stepSubStarted = true
      try {
        const sub = (async () => {
          try {
            for await (const ev of ctx.event.subscribe({
              types: ["session.step.failed"],
              signal: abortState.controller.signal,
            })) {
              try {
                const proxyEnv = String(process.env.HTTPS_PROXY || process.env.HTTP_PROXY || "none")
                if (proxyEnv === "none") continue
                const errType = ev && ev.data && ev.data.error && ev.data.error.type
                if (errType === "provider.free-limit") {
                  logLine(`session.step.failed provider.free-limit session=${ev.data.sessionID} -> pre-rotating IP for next turn`)
                  await rotateProxyEgress("step-failed-free-limit")
                }
              } catch {}
            }
          } catch {}
        })()
        void sub
      } catch {}
    }

    return () => {
      try {
        abortState.controller.abort()
      } catch {}
    }
  },
}
