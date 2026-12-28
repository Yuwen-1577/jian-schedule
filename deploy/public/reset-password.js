(function () {
  const STORAGE_KEY = 'ss_recovery_ctx_v1';
  const MAX_CACHE_AGE_MS = 20 * 60 * 1000;
  const heading = document.getElementById('page-heading');
  const subText = document.getElementById('page-sub');
  const form = document.getElementById('reset-form');
  const pw1 = document.getElementById('pw1');
  const pw2 = document.getElementById('pw2');
  const toggleBtn = document.getElementById('toggle-pw');
  const btn = document.getElementById('submit-btn');
  const status = document.getElementById('status');

  function show(kind, msg) {
    status.className = 'banner ' + kind;
    status.textContent = msg;
  }

  toggleBtn.addEventListener('click', function () {
    const nextType = pw1.type === 'password' ? 'text' : 'password';
    pw1.type = nextType;
    pw2.type = nextType;
    toggleBtn.textContent = nextType === 'password' ? '显示' : '隐藏';
  });

  function saveRecoveryCtx(ctx) {
    try {
      sessionStorage.setItem(STORAGE_KEY, JSON.stringify(ctx));
    } catch (_) {}
  }

  function loadRecoveryCtx() {
    try {
      const raw = sessionStorage.getItem(STORAGE_KEY);
      if (!raw) return null;
      const parsed = JSON.parse(raw);
      if (
        !parsed ||
        ((typeof parsed.accessToken !== 'string' || !parsed.accessToken) &&
          (typeof parsed.tokenHash !== 'string' || !parsed.tokenHash))
      ) {
        return null;
      }
      if (Date.now() - (Number(parsed.ts) || 0) > MAX_CACHE_AGE_MS) {
        sessionStorage.removeItem(STORAGE_KEY);
        return null;
      }
      return parsed;
    } catch (_) {
      return null;
    }
  }

  function clearRecoveryCtx() {
    try { sessionStorage.removeItem(STORAGE_KEY); } catch (_) {}
  }

  const queryParams = new URLSearchParams(window.location.search || '');
  const rawHash = (window.location.hash || '').replace(/^#/, '');
  const hashParams = new URLSearchParams(rawHash);

  let accessToken = hashParams.get('access_token') || '';
  let flowType = hashParams.get('type') || queryParams.get('type') || '';
  let apiKey = queryParams.get('apikey') || hashParams.get('apikey') || '';
  let tokenHash = queryParams.get('token_hash') || '';
  const errCode = hashParams.get('error') || queryParams.get('error') || '';
  const errDesc =
    hashParams.get('error_description') ||
    queryParams.get('error_description') ||
    '';

  // 先缓存（同时支持 access_token 与 WEB-02 token_hash）到当前标签页 sessionStorage，再清除地址栏敏感参数
  if ((accessToken || tokenHash) && (!flowType || flowType === 'recovery')) {
    saveRecoveryCtx({
      accessToken: accessToken,
      tokenHash: tokenHash,
      apiKey: apiKey,
      ts: Date.now()
    });
  } else if (!accessToken && !tokenHash && !errCode && !flowType) {
    const cached = loadRecoveryCtx();
    if (cached) {
      accessToken = cached.accessToken || '';
      tokenHash = cached.tokenHash || '';
      apiKey = apiKey || cached.apiKey || '';
      flowType = 'recovery';
    }
  }

  if (rawHash || window.location.search) {
    history.replaceState(null, '', window.location.pathname);
  }

  if (errCode) {
    clearRecoveryCtx();
    form.style.display = 'none';
    show('err', '验证链接已失效或无法验证：' + (errDesc || errCode) + '。请回到简课表客户端重新发起操作。');
    return;
  }

  // 处理注册邮箱验证激活（MAILER_AUTOCONFIRM=false）与邮箱变更确认回调
  if (flowType === 'signup' || flowType === 'email' || flowType === 'magiclink' || flowType === 'email_change') {
    clearRecoveryCtx();
    form.style.display = 'none';
    heading.textContent = '邮箱验证成功';
    subText.textContent = '你的简课表云同步账号已激活，可以返回客户端登录使用。';
    if (accessToken) {
      show('ok', '账号邮箱已验证激活！现在可以关闭本页面，返回简课表客户端直接登录，立即开启多端同步与每日 20 次免费 AI 额度。');
      return;
    }
    if (tokenHash) {
      show('ok', '正在完成邮箱激活验证…');
      const verifyHeaders = { 'Content-Type': 'application/json' };
      if (apiKey) verifyHeaders['apikey'] = apiKey;
      fetch('/auth/v1/verify', {
        method: 'POST',
        headers: verifyHeaders,
        body: JSON.stringify({ token_hash: tokenHash, type: flowType })
      })
        .then(function (r) {
          if (r.ok) {
            show('ok', '账号邮箱已验证激活！现在可以关闭本页面，返回简课表客户端直接登录，立即开启多端同步与每日 20 次免费 AI 额度。');
          } else {
            show('err', '邮箱验证链接已过期或已被使用，请回到简课表客户端尝试登录或重新注册。');
          }
        })
        .catch(function () {
          show('err', '网络请求失败，请稍后刷新或重新点击邮件中的验证链接。');
        });
      return;
    }
  }

  async function ensureAccessToken() {
    if (accessToken) return accessToken;
    if (!tokenHash) return '';
    const headers = { 'Content-Type': 'application/json' };
    if (apiKey) headers['apikey'] = apiKey;
    const verifyResp = await fetch('/auth/v1/verify', {
      method: 'POST',
      headers: headers,
      body: JSON.stringify({ token_hash: tokenHash, type: 'recovery' })
    });
    if (!verifyResp.ok) return '';
    const verifyData = await verifyResp.json().catch(function () { return {}; });
    if (verifyData && typeof verifyData.access_token === 'string' && verifyData.access_token) {
      accessToken = verifyData.access_token;
      saveRecoveryCtx({ accessToken: accessToken, apiKey: apiKey, ts: Date.now() });
      return accessToken;
    }
    return '';
  }

  if ((!accessToken && !tokenHash) || (flowType && flowType !== 'recovery')) {
    form.style.display = 'none';
    show('err', '未检测到有效的密码重置凭证。请从重置邮件中的链接直接打开本页面，或在简课表客户端重新发送重置邮件。');
    return;
  }

  form.addEventListener('submit', async function (e) {
    e.preventDefault();
    const v1 = pw1.value;
    const v2 = pw2.value;
    if (v1.length < 6) {
      show('err', '新密码长度不能少于 6 位。');
      pw1.focus();
      return;
    }
    if (v1 !== v2) {
      show('err', '两次输入的密码不一致，请重新核对。');
      pw2.focus();
      return;
    }

    btn.disabled = true;
    btn.textContent = '正在提交…';
    status.className = 'banner';

    try {
      const token = await ensureAccessToken();
      if (!token) {
        clearRecoveryCtx();
        show('err', '重置链接已过期或已使用，请返回简课表客户端重新发送重置邮件。');
        return;
      }

      const reqHeaders = {
        'Content-Type': 'application/json',
        'Authorization': 'Bearer ' + token
      };
      if (apiKey) reqHeaders['apikey'] = apiKey;

      const resp = await fetch('/auth/v1/user', {
        method: 'PUT',
        headers: reqHeaders,
        body: JSON.stringify({ password: v1 })
      });

      if (resp.ok) {
        clearRecoveryCtx();
        form.style.display = 'none';
        show('ok', '密码重置成功！现在可以关闭本页面，返回简课表客户端使用新密码登录。');
        return;
      }

      if (resp.status === 401 || resp.status === 403) {
        clearRecoveryCtx();
      }

      let detail = 'HTTP ' + resp.status;
      try {
        const data = await resp.json();
        detail = data.msg || data.error_description || data.error || detail;
      } catch (_) {}
      show('err', '密码重置失败：' + detail + '（若链接已过期，请返回客户端重新发送重置邮件）。');
    } catch (_) {
      show('err', '网络请求失败，请检查网络连接后重试。');
    } finally {
      btn.disabled = false;
      btn.textContent = '确认重置密码';
    }
  });
})();
