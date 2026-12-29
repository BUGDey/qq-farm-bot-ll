#!/usr/bin/env node
'use strict';

// JSON 文件操作与安装流程分离，原生模式和 Docker 使用同一份实现。
const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');

function readJson(file, fallback = {}) {
    if (!fs.existsSync(file)) return fallback;
    // 配置损坏时中止，避免把已有账号和设置覆盖为空对象。
    const raw = fs.readFileSync(file, 'utf8');
    const value = JSON.parse(raw.charCodeAt(0) === 0xfeff ? raw.slice(1) : raw);
    if (!value || typeof value !== 'object' || Array.isArray(value)) throw new Error('Invalid JSON object: ' + file);
    return value;
}

function writePrivate(file, contents) {
    fs.mkdirSync(path.dirname(file), { recursive: true });
    const temp = file + '.' + process.pid + '.tmp';
    try {
        fs.writeFileSync(temp, contents, { mode: 0o600 });
        fs.chmodSync(temp, 0o600);
        fs.renameSync(temp, file);
    } finally {
        fs.rmSync(temp, { force: true });
    }
}

function writeJson(file, value) {
    writePrivate(file, JSON.stringify(value, null, 2) + '\n');
}

function configureStore(file, endpoint, signature) {
    const store = readJson(file);
    store.loginSettings = {
        ...store.loginSettings,
        qqQrLogin: true,
        napCatEndpoint: endpoint,
        napCatSignature: signature,
    };
    writeJson(file, store);
}

function configureNative(napcatRoot, pluginSource, tokenFile, token) {
    if (!token || /[\r\n]/.test(token)) throw new Error('Invalid NapCat token');
    const entry = path.join(napcatRoot, 'napcat.mjs');
    let code = fs.readFileSync(entry, 'utf8');
    const plugin = '"qq-miniapp-openauth"';
    if (!code.includes(plugin)) {
        const marker = '"napcat-plugin-qce"';
        if (!code.includes(marker)) throw new Error('NapCat plugin whitelist marker not found');
        code = code.replace(marker, marker + ',\n  ' + plugin);
    }
    // 先解析已有配置并检查插件文件，再改动安装，错误时保留旧配置。
    const webuiFile = path.join(napcatRoot, 'config', 'webui.json');
    const webui = readJson(webuiFile);
    const pluginsFile = path.join(napcatRoot, 'config', 'plugins.json');
    const plugins = readJson(pluginsFile);
    if (!fs.existsSync(path.join(pluginSource, 'package.json'))) throw new Error('Bundled NapCat plugin is missing');
    fs.cpSync(pluginSource, path.join(napcatRoot, 'plugins', 'qq-miniapp-openauth'), { recursive: true });
    fs.writeFileSync(entry, code);
    writeJson(webuiFile, { ...webui, host: '127.0.0.1', port: 6099, token });
    writeJson(pluginsFile, { ...plugins, 'qq-miniapp-openauth': true });
    writeJson(path.join(napcatRoot, 'config', 'plugins', 'qq-miniapp-openauth', 'config.json'), { token });
    writePrivate(tokenFile, token + '\n');
}

function resetAdmin(file, newSecret) {
    if (!newSecret || newSecret.length < 6) throw new Error('New credential must contain at least 6 characters');
    const previous = readJson(file);
    const current = previous.admin || previous;
    const salt = crypto.randomBytes(32).toString('hex');
    const digest = crypto.pbkdf2Sync(newSecret, salt, 100000, 64, 'sha512').toString('hex');
    const admin = {
        ...current,
        username: current.username || 'admin',
        password: salt + ':' + digest,
        createdAt: current.createdAt || Date.now(),
        mustChangePassword: true,
    };
    if (fs.existsSync(file)) writePrivate(file + '.bak', fs.readFileSync(file));
    writeJson(file, { admin });
    writeJson(path.join(path.dirname(file), 'login-attempts.json'), {});
    return admin.username;
}

function main(args) {
    const [action, ...values] = args;
    switch (action) {
        case 'configure-native': return configureNative(...values);
        case 'configure-store': return configureStore(...values);
        case 'reset-admin': return console.log(resetAdmin(...values));
        default: throw new Error('Unknown manager helper action: ' + action);
    }
}

// node - 从标准输入运行时 require.main 为空，但仍应执行 CLI。
if (require.main === module || !module.parent) {
    try { main(process.argv.slice(2)); }
    catch (error) { console.error('[qq-farm] ' + error.message); process.exitCode = 1; }
}

module.exports = { configureNative, configureStore, readJson, resetAdmin };
