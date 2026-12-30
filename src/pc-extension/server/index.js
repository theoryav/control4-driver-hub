#!/usr/bin/env node
// Control4 Driver Hub bridge for Claude Desktop.
// Passes MCP messages between Claude (stdio) and the Driver Hub agent on the
// Control4 controller (HTTP on the home network). No dependencies.
// Settings come from the extension's settings page: HUB_URL and HUB_PASSWORD.
'use strict';
const fs = require('fs');
const path = require('path');
const readline = require('readline');

const HUB_URL = (process.env.HUB_URL || '').trim().replace(/\/+$/, '');
const HUB_PASSWORD = process.env.HUB_PASSWORD || '';
const TIMEOUT_MS = 75000; // run_action may wait up to 60 s on the controller
const VERSION = '0.1.1';

let fallbackTools = [];
try { fallbackTools = JSON.parse(fs.readFileSync(path.join(__dirname, 'tools.json'), 'utf8')); } catch (e) { /* none */ }

function log(...a) { process.stderr.write('[driver-hub-bridge] ' + a.join(' ') + '\n'); }
function out(msg) { process.stdout.write(JSON.stringify(msg) + '\n'); }

function endpoint() {
  if (!HUB_URL) return null;
  let u = HUB_URL;
  if (!/^https?:\/\//i.test(u)) u = 'http://' + u;
  if (!/\/mcp$/.test(u)) u += '/mcp';
  return u;
}

function hubDownText(err) {
  return 'The Control4 Driver Hub did not answer (' + err + '). ' +
    'Check that "MCP Server" is On in the Driver Hub agent in Composer (it turns itself off on a timer), ' +
    'that the Hub address and password in this extension\'s settings match, and that this PC is on the home network.';
}

async function forward(msg) {
  const url = endpoint();
  if (!url) throw new Error('no Hub address set in the extension settings');
  const ctrl = new AbortController();
  const t = setTimeout(() => ctrl.abort(), TIMEOUT_MS);
  try {
    const res = await fetch(url, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'Accept': 'application/json, text/event-stream',
        'Authorization': 'Bearer ' + HUB_PASSWORD,
      },
      body: JSON.stringify(msg),
      signal: ctrl.signal,
    });
    const text = await res.text();
    if (res.status === 202 || text.trim() === '') return null;
    if (res.status === 401) throw new Error('wrong password (HTTP 401)');
    if (res.status === 429) throw new Error('this PC is blocked for 15 minutes after wrong passwords (HTTP 429)');
    try { return JSON.parse(text); } catch (e) { throw new Error('HTTP ' + res.status + ': ' + text.slice(0, 200)); }
  } catch (e) {
    if (e.name === 'AbortError') throw new Error('timed out');
    throw new Error(e.cause && e.cause.code ? e.cause.code : e.message);
  } finally {
    clearTimeout(t);
  }
}

// Answers Claude locally when the controller can't be reached, so the extension
// still loads and every tool call explains what to check.
function localAnswer(msg, err) {
  if (msg.id === undefined || msg.id === null) return null;
  const a = localAnswerInner(msg, err);
  if (a && a.result) {
    // newer MCP clients require resultType on every result
    a.result.resultType = 'complete';
    a.result._meta = Object.assign({}, a.result._meta, { 'io.modelcontextprotocol/serverInfo': { name: 'control4-driver-hub-bridge', version: VERSION } });
  }
  return a;
}

function localAnswerInner(msg, err) {
  switch (msg.method) {
    case 'server/discover':
      return { jsonrpc: '2.0', id: msg.id, result: {
        supportedVersions: ['2026-07-28', '2025-11-25', '2025-06-18', '2025-03-26', '2024-11-05'],
        capabilities: { tools: {} }, ttlMs: 10000, cacheScope: 'private',
        instructions: 'Control4 Driver Hub (via this PC). The controller is not answering right now: ' + err } };
    case 'initialize':
      return { jsonrpc: '2.0', id: msg.id, result: {
        protocolVersion: (msg.params && msg.params.protocolVersion) || '2025-06-18',
        capabilities: { tools: { listChanged: false } },
        serverInfo: { name: 'control4-driver-hub-bridge', version: VERSION },
        instructions: 'Control4 Driver Hub (via this PC). The controller is not answering right now: ' + err } };
    case 'tools/list':
      return { jsonrpc: '2.0', id: msg.id, result: { tools: fallbackTools, ttlMs: 10000, cacheScope: 'private' } };
    case 'tools/call':
      return { jsonrpc: '2.0', id: msg.id, result: { isError: true, content: [{ type: 'text', text: hubDownText(err) }] } };
    case 'ping':
      return { jsonrpc: '2.0', id: msg.id, result: {} };
    case 'resources/list':
      return { jsonrpc: '2.0', id: msg.id, result: { resources: [] } };
    case 'prompts/list':
      return { jsonrpc: '2.0', id: msg.id, result: { prompts: [] } };
    default:
      return { jsonrpc: '2.0', id: msg.id, error: { code: -32603, message: hubDownText(err) } };
  }
}

async function handle(line) {
  line = line.trim();
  if (!line) return;
  let msg;
  try { msg = JSON.parse(line); } catch (e) {
    out({ jsonrpc: '2.0', id: null, error: { code: -32700, message: 'Parse error' } });
    return;
  }
  try {
    const reply = await forward(msg);
    if (reply !== null) out(reply);
  } catch (e) {
    log('hub error:', e.message);
    if (Array.isArray(msg)) {
      const answers = msg.map((m) => localAnswer(m, e.message)).filter(Boolean);
      if (answers.length) out(answers);
      return;
    }
    const a = localAnswer(msg, e.message);
    if (a) out(a);
  }
}

const rl = readline.createInterface({ input: process.stdin });
rl.on('line', (line) => { handle(line); });
rl.on('close', () => process.exit(0));
log('started; hub endpoint', endpoint() || '(not set)');
