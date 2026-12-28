(function () {
  const loginView = document.getElementById('login-view');
  const appView = document.getElementById('app-view');
  const loginForm = document.getElementById('login-form');
  const loginErr = document.getElementById('login-err');
  const loginBtn = document.getElementById('login-btn');
  const toastEl = document.getElementById('toast');

  let activeTab = 'overview';
  let currentConfig = { daily_ai_quota: 20, global_daily_ai_quota: 300 };
  let toastTimer = null;
  let autoRefreshTimer = null;
  const USER_PAGE_SIZE = 50;
  const LOG_PAGE_SIZE = 80;
  let userOffset = 0;
  let logOffset = 0;
  let latestUsersRows = [];
  let latestLogsRows = [];

  if (window.location.host) {
    const hostEl = document.getElementById('login-host');
    if (hostEl) hostEl.textContent = window.location.host;
  }

  // Theme
  const savedTheme = localStorage.getItem('ss_admin_theme') || 'dark';
  document.documentElement.setAttribute('data-theme', savedTheme);
  document.getElementById('admin-theme-btn').addEventListener('click', function () {
    const next = document.documentElement.getAttribute('data-theme') === 'dark' ? 'light' : 'dark';
    document.documentElement.setAttribute('data-theme', next);
    localStorage.setItem('ss_admin_theme', next);
  });

  function showToast(msg) {
    toastEl.textContent = msg;
    toastEl.classList.add('show');
    clearTimeout(toastTimer);
    toastTimer = setTimeout(function () { toastEl.classList.remove('show'); }, 2500);
  }

  function esc(str) {
    return String(str == null ? '' : str)
      .replace(/&/g, '&amp;').replace(/</g, '&lt;')
      .replace(/>/g, '&gt;').replace(/"/g, '&quot;');
  }

  function fmtTime(iso) {
    if (!iso) return '—';
    const d = new Date(iso);
    if (isNaN(d.getTime())) return '—';
    return d.toLocaleString('zh-CN', {
      hour12: false,
      year: 'numeric',
      month: '2-digit',
      day: '2-digit',
      hour: '2-digit',
      minute: '2-digit',
      second: '2-digit'
    });
  }

  function downloadCsv(filename, headers, rows) {
    function safeCell(val) {
      let s = String(val == null ? '' : val).replace(/\r?\n/g, ' ');
      if (/^[=+\-@\t\r]/.test(s)) s = "'" + s;
      if (/[",]/.test(s)) s = '"' + s.replace(/"/g, '""') + '"';
      return s;
    }
    const lines = [headers.map(safeCell).join(',')];
    rows.forEach(function (r) { lines.push(r.map(safeCell).join(',')); });
    const blob = new Blob(['\uFEFF' + lines.join('\r\n')], { type: 'text/csv;charset=utf-8;' });
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    a.href = url;
    a.download = filename;
    document.body.appendChild(a);
    a.click();
    document.body.removeChild(a);
    URL.revokeObjectURL(url);
  }

  function fmtBytes(n) {
    if (n >= 1048576) return (n / 1048576).toFixed(2) + ' MB';
    if (n >= 1024) return (n / 1024).toFixed(1) + ' KB';
    return n + ' B';
  }

  async function api(path, opts) {
    const options = Object.assign({ credentials: 'same-origin' }, opts || {});
    options.headers = Object.assign({ 'X-Requested-With': 'fetch' }, options.headers || {});
    const res = await fetch('/admin/api' + path, options);
    const data = await res.json().catch(function () { return {}; });
    if (res.status === 401 && path !== '/login' && path !== '/session') {
      showLogin();
      throw new Error(data.error || '登录已过期');
    }
    if (!res.ok) throw new Error(data.error || ('HTTP ' + res.status));
    return data;
  }

  function showLogin() {
    appView.classList.add('hidden');
    loginView.classList.remove('hidden');
  }

  function showApp(username) {
    document.getElementById('cur-admin').textContent = username || 'admin';
    loginView.classList.add('hidden');
    appView.classList.remove('hidden');
    loadAll();
  }

  // Tabs
  const tabTitles = {
    overview: '总览看板',
    users: '用户管理',
    logs: 'AI 调用审计日志',
    system: '自动备份与运行时配置'
  };
  document.querySelectorAll('.nav-item').forEach(function (btn) {
    btn.addEventListener('click', function () {
      activeTab = btn.getAttribute('data-tab');
      document.querySelectorAll('.nav-item').forEach(function (b) { b.classList.toggle('active', b === btn); });
      Object.keys(tabTitles).forEach(function (k) {
        document.getElementById('tab-' + k).classList.toggle('hidden', k !== activeTab);
      });
      document.getElementById('page-title').textContent = tabTitles[activeTab];
      if (activeTab === 'users') loadUsers();
      if (activeTab === 'logs') loadLogs();
    });
  });

  function renderBarChart(containerId, items, primaryKey, secondaryKey, color1, color2) {
    const el = document.getElementById(containerId);
    if (!items || items.length === 0) {
      el.innerHTML = '<div class="empty-row">暂无趋势数据</div>';
      return;
    }
    const maxVal = Math.max(1, ...items.map(function (it) {
      return (Number(it[primaryKey]) || 0) + (secondaryKey ? (Number(it[secondaryKey]) || 0) : 0);
    }));
    const w = 520, h = 165, padL = 28, padR = 8, padT = 12, padB = 24;
    const innerW = w - padL - padR;
    const innerH = h - padT - padB;
    const step = innerW / items.length;
    const barW = Math.max(8, Math.min(20, step * 0.56));

    let svg = '<svg viewBox="0 0 ' + w + ' ' + h + '" role="img" aria-label="14天趋势图">';
    for (let g = 0; g <= 2; g++) {
      const y = padT + (innerH * g / 2);
      const v = Math.round(maxVal * (1 - g / 2));
      svg += '<line x1="' + padL + '" y1="' + y + '" x2="' + (w - padR) + '" y2="' + y + '" stroke="var(--border)" stroke-dasharray="3 3" />';
      svg += '<text x="' + (padL - 5) + '" y="' + (y + 3) + '" text-anchor="end" fill="var(--ink-soft)" font-size="9" font-family="var(--font-mono)">' + v + '</text>';
    }
    items.forEach(function (it, idx) {
      const v1 = Number(it[primaryKey]) || 0;
      const v2 = secondaryKey ? (Number(it[secondaryKey]) || 0) : 0;
      const x = padL + idx * step + (step - barW) / 2;
      const h1 = (v1 / maxVal) * innerH;
      const h2 = (v2 / maxVal) * innerH;
      const y1 = padT + innerH - h1;
      const y2 = y1 - h2;
      const tip = it.day + '：' + v1 + (secondaryKey ? (' 成功 / ' + v2 + ' 退款') : ' 人');
      if (h1 > 0) {
        svg += '<rect x="' + x + '" y="' + y1 + '" width="' + barW + '" height="' + h1 + '" rx="3" fill="' + color1 + '"><title>' + esc(tip) + '</title></rect>';
      } else {
        svg += '<rect x="' + x + '" y="' + (padT + innerH - 2) + '" width="' + barW + '" height="2" rx="1" fill="var(--border)"><title>' + esc(tip) + '</title></rect>';
      }
      if (h2 > 0) {
        svg += '<rect x="' + x + '" y="' + y2 + '" width="' + barW + '" height="' + h2 + '" rx="3" fill="' + color2 + '"><title>' + esc(tip) + '</title></rect>';
      }
      if (idx % 2 === 0 || idx === items.length - 1) {
        svg += '<text x="' + (x + barW / 2) + '" y="' + (h - 6) + '" text-anchor="middle" fill="var(--ink-soft)" font-size="9" font-family="var(--font-mono)">' + esc(it.day) + '</text>';
      }
    });
    svg += '</svg>';
    el.innerHTML = svg;
  }

  async function loadOverview() {
    const data = await api('/overview');
    const ov = data.overview || {};
    const users = ov.users || {};
    const ai = ov.ai || {};
    const cfg = data.config || {};
    currentConfig = cfg;

    document.getElementById('last-updated').textContent = '数据刷新于 ' + fmtTime(ov.generated_at || new Date().toISOString());
    document.getElementById('nav-user-cnt').textContent = users.total || 0;
    const stuck = ai.stuck_reserved || 0;
    const stuckEl = document.getElementById('nav-stuck-cnt');
    stuckEl.textContent = stuck;
    stuckEl.classList.toggle('hidden', stuck === 0);

    document.getElementById('kpi-users-total').textContent = users.total || 0;
    document.getElementById('kpi-users-7d').textContent = '+' + (users.last_7d_new || 0) + ' / 7日';
    document.getElementById('kpi-users-sub').textContent = '今日新增 ' + (users.today_new || 0) + ' · 封禁 ' + (users.banned || 0);

    const globalCap = cfg.global_daily_ai_quota;
    const activeToday = ai.today_active || 0;
    if (typeof globalCap === 'number' && globalCap > 0) {
      const pct = Math.min(100, Math.round((activeToday / globalCap) * 100));
      document.getElementById('kpi-ai-today').textContent = activeToday + ' / ' + globalCap;
      document.getElementById('kpi-ai-pct').textContent = pct + '%';
      document.getElementById('kpi-ai-bar').style.width = pct + '%';
      document.getElementById('kpi-ai-bar').style.background = pct >= 85 ? 'var(--err)' : (pct >= 60 ? 'var(--warn)' : 'var(--accent)');
    } else {
      document.getElementById('kpi-ai-today').textContent = activeToday + ' / 未限额';
      document.getElementById('kpi-ai-pct').textContent = '未限额';
      document.getElementById('kpi-ai-bar').style.width = '0%';
      document.getElementById('kpi-ai-bar').style.background = 'var(--accent)';
    }
    document.getElementById('kpi-ai-sub').textContent =
      '成功 ' + (ai.today_succeeded || 0) + ' · 退款 ' + (ai.today_refunded || 0) + ' · 识图 ' + (ai.today_vision || 0) + ' · 单人限 ' + (cfg.daily_ai_quota || 20);

    const tables = ov.tables || [];
    const totalRows = tables.reduce(function (s, t) { return s + (Number(t.active_rows) || 0); }, 0);
    document.getElementById('kpi-rows-total').textContent = totalRows;

    const backups = data.backups || [];
    document.getElementById('kpi-backup-badge').textContent = backups.length > 0 ? ('最新 ' + fmtBytes(backups[0].sizeBytes)) : '暂无备份';

    renderBarChart('chart-ai', ai.daily_series_14d || [], 'succeeded', 'refunded', 'var(--accent)', 'var(--warn)');
    renderBarChart('chart-users', ov.users_series_14d || [], 'count', null, 'var(--ok)', null);

    // Services health
    const svcs = data.services || {};
    const svcEntries = [
      { name: 'GoTrue 账号认证 (auth)', info: svcs.auth },
      { name: 'PostgREST 数据同步 (rest)', info: svcs.rest },
      { name: 'AI 代理与配额引擎 (ai-proxy)', info: svcs.ai_proxy }
    ];
    const allOk = svcEntries.every(function (s) { return s.info && s.info.ok; });
    const ovBadge = document.getElementById('svc-overall');
    ovBadge.textContent = allOk ? '全部健康' : '存在异常';
    ovBadge.className = 'badge ' + (allOk ? 'badge-ok' : 'badge-err');
    document.getElementById('svc-list').innerHTML = svcEntries.map(function (s) {
      const ok = s.info && s.info.ok;
      const lat = s.info ? (s.info.latencyMs + ' ms') : '—';
      return '<div class="svc-row"><span>' + esc(s.name) + '</span><span style="display:flex;gap:8px;align-items:center;"><span class="mono" style="font-size:0.76rem;color:var(--ink-soft);">' + esc(lat) + '</span><span class="badge ' + (ok ? 'badge-ok' : 'badge-err') + '">' + (ok ? 'HTTP ' + s.info.status : '离线') + '</span></span></div>';
    }).join('');

    // Table bars
    const maxRows = Math.max(1, ...tables.map(function (t) { return Number(t.active_rows) || 0; }));
    document.getElementById('tbl-bars').innerHTML = tables.map(function (t) {
      const n = Number(t.active_rows) || 0;
      const del = Number(t.deleted_rows) || 0;
      const w = Math.round((n / maxRows) * 100);
      return '<div class="tbl-bar-row"><span>' + esc(t.label || t.name) + '</span><div class="tbl-bar-track"><div class="tbl-bar-fill" style="width:' + w + '%"></div></div><span class="mono" style="text-align:right;" title="软删除 ' + del + '">' + n + '</span></div>';
    }).join('');

    // Backups table
    document.getElementById('backups-tbody').innerHTML = backups.length === 0
      ? '<tr><td colspan="3" class="empty-row">暂未检测到 .sql.gz 备份文件</td></tr>'
      : backups.map(function (b) {
          return '<tr><td class="mono">' + esc(b.name) + '</td><td class="mono">' + fmtBytes(b.sizeBytes) + '</td><td class="mono">' + fmtTime(b.modifiedAt) + '</td></tr>';
        }).join('');

    // Config grid
    const cfgItems = [
      ['服务域名', cfg.api_domain || '—'],
      ['托管 AI 模型', cfg.deepseek_model || 'deepseek-flash'],
      ['单人每日额度', (cfg.daily_ai_quota || 20) + ' 次 / 天'],
      ['全站每日熔断', cfg.global_daily_ai_quota ? (cfg.global_daily_ai_quota + ' 次 / 天') : '未启用'],
      ['最大输出 Token', cfg.upstream_max_tokens || 8192],
      ['免验证秒注册', cfg.mailer_autoconfirm ? '已开启' : '需验证邮箱'],
      ['发信 SMTP', cfg.smtp_configured ? (cfg.smtp_host || '已配置') : '未配置'],
      ['开放新用户注册', cfg.disable_signup ? '已关闭' : '已开放']
    ];
    document.getElementById('cfg-grid').innerHTML = cfgItems.map(function (pair) {
      return '<div class="cfg-item"><span class="cfg-k">' + esc(pair[0]) + '</span><span class="cfg-v">' + esc(pair[1]) + '</span></div>';
    }).join('');
  }

  async function loadBalance() {
    const btn = document.getElementById('check-bal-btn');
    btn.disabled = true;
    btn.textContent = '查询中…';
    try {
      const data = await api('/balance');
      if (!data.configured) {
        document.getElementById('kpi-balance').textContent = '未配置 Key';
        return;
      }
      if (data.supported === false) {
        document.getElementById('kpi-balance').textContent = '非官方源';
        document.getElementById('kpi-balance-sub').textContent =
          '当前上游 (' + (data.providerOrigin || '自定义网关') + ') 不支持 DeepSeek 余额查询';
        return;
      }
      const infos = data.balances || [];
      const cny = infos.find(function (b) { return b.currency === 'CNY'; }) || infos[0];
      if (cny) {
        document.getElementById('kpi-balance').textContent = (cny.currency === 'CNY' ? '¥' : '$') + cny.total_balance;
        document.getElementById('kpi-balance-sub').textContent =
          '可用状态：' + (data.is_available ? '正常' : '已停用') + ' · 充值余额 ' + cny.topped_up_balance;
      } else {
        document.getElementById('kpi-balance').textContent = '无余额记录';
      }
    } catch (e) {
      showToast('查询余额失败：' + e.message);
    } finally {
      btn.disabled = false;
      btn.textContent = '实时查询';
    }
  }

  async function loadUsers() {
    const q = encodeURIComponent(document.getElementById('user-search').value.trim());
    const tbody = document.getElementById('users-tbody');
    const prevBtn = document.getElementById('users-prev-btn');
    const nextBtn = document.getElementById('users-next-btn');
    const pageInfo = document.getElementById('users-page-info');
    tbody.innerHTML = '<tr><td colspan="8" class="empty-row">加载中…</td></tr>';
    try {
      const data = await api('/users?q=' + q + '&limit=' + (USER_PAGE_SIZE + 1) + '&offset=' + userOffset);
      const rawUsers = data.users || [];
      const hasNext = rawUsers.length > USER_PAGE_SIZE;
      const users = hasNext ? rawUsers.slice(0, USER_PAGE_SIZE) : rawUsers;
      latestUsersRows = users;
      const pageNo = Math.floor(userOffset / USER_PAGE_SIZE) + 1;
      pageInfo.textContent = '第 ' + pageNo + ' 页 · 本页 ' + users.length + ' 条';
      prevBtn.disabled = userOffset <= 0;
      nextBtn.disabled = !hasNext;
      if (users.length === 0) {
        tbody.innerHTML = '<tr><td colspan="8" class="empty-row">暂无匹配的注册用户</td></tr>';
        return;
      }
      const daily = currentConfig.daily_ai_quota || 20;
      tbody.innerHTML = users.map(function (u) {
        const banned = u.banned_until && new Date(u.banned_until) > new Date();
        return '<tr>' +
          '<td><div><strong>' + esc(u.email || '(无邮箱)') + '</strong></div><div class="mono" style="font-size:0.71rem;color:var(--ink-soft);">' + esc(u.id) + '</div></td>' +
          '<td><span class="badge ' + (banned ? 'badge-err' : 'badge-ok') + '">' + (banned ? '已封禁' : '正常') + '</span></td>' +
          '<td class="mono">' + (u.today_ai_used || 0) + ' / ' + daily + '</td>' +
          '<td class="mono">' + (u.total_ai_used || 0) + '</td>' +
          '<td class="mono">' + (u.active_records || 0) + '</td>' +
          '<td class="mono">' + fmtTime(u.created_at) + '</td>' +
          '<td class="mono">' + fmtTime(u.last_sign_in_at) + '</td>' +
          '<td><button class="btn btn-sm ' + (banned ? 'btn-ok' : 'btn-danger') + '" data-ban-uid="' + esc(u.id) + '" data-ban-next="' + (!banned) + '" data-ban-email="' + esc(u.email) + '" type="button">' + (banned ? '解封' : '封禁') + '</button></td>' +
          '</tr>';
      }).join('');

      tbody.querySelectorAll('[data-ban-uid]').forEach(function (btn) {
        btn.addEventListener('click', async function () {
          const uid = btn.getAttribute('data-ban-uid');
          const nextBan = btn.getAttribute('data-ban-next') === 'true';
          const email = btn.getAttribute('data-ban-email');
          if (!confirm((nextBan ? '确认封禁账号 ' : '确认解封账号 ') + email + '？')) return;
          btn.disabled = true;
          try {
            await api('/users/ban', {
              method: 'POST',
              headers: { 'Content-Type': 'application/json' },
              body: JSON.stringify({ userId: uid, banned: nextBan })
            });
            showToast(nextBan ? '已封禁该账号' : '已解封该账号');
            await Promise.all([loadUsers(), loadOverview()]);
          } catch (e) {
            showToast('操作失败：' + e.message);
            btn.disabled = false;
          }
        });
      });
    } catch (e) {
      tbody.innerHTML = '<tr><td colspan="8" class="empty-row">加载失败：' + esc(e.message) + '</td></tr>';
    }
  }

  async function loadLogs() {
    const st = encodeURIComponent(document.getElementById('log-status').value);
    const kd = encodeURIComponent(document.getElementById('log-kind').value);
    const q = encodeURIComponent(document.getElementById('log-search').value.trim());
    const tbody = document.getElementById('logs-tbody');
    const prevBtn = document.getElementById('logs-prev-btn');
    const nextBtn = document.getElementById('logs-next-btn');
    const pageInfo = document.getElementById('logs-page-info');
    tbody.innerHTML = '<tr><td colspan="6" class="empty-row">加载中…</td></tr>';
    try {
      const data = await api('/ai-logs?status=' + st + '&kind=' + kd + '&q=' + q + '&limit=' + (LOG_PAGE_SIZE + 1) + '&offset=' + logOffset);
      const rawLogs = data.logs || [];
      const hasNext = rawLogs.length > LOG_PAGE_SIZE;
      const logs = hasNext ? rawLogs.slice(0, LOG_PAGE_SIZE) : rawLogs;
      latestLogsRows = logs;
      const pageNo = Math.floor(logOffset / LOG_PAGE_SIZE) + 1;
      pageInfo.textContent = '第 ' + pageNo + ' 页 · 本页 ' + logs.length + ' 条';
      prevBtn.disabled = logOffset <= 0;
      nextBtn.disabled = !hasNext;
      if (logs.length === 0) {
        tbody.innerHTML = '<tr><td colspan="6" class="empty-row">暂无 AI 调用记录</td></tr>';
        return;
      }
      tbody.innerHTML = logs.map(function (l) {
        const stCls = l.status === 'succeeded' ? 'badge-ok' : (l.status === 'refunded' ? 'badge-warn' : 'badge-slate');
        return '<tr>' +
          '<td class="mono">' + fmtTime(l.created_at) + '</td>' +
          '<td>' + esc(l.email || l.owner_id) + '</td>' +
          '<td><span class="badge ' + (l.kind === 'vision' ? 'badge-warn' : 'badge-muted') + '">' + esc(l.kind) + '</span></td>' +
          '<td class="mono">' + esc(l.model) + '</td>' +
          '<td><span class="badge ' + stCls + '">' + esc(l.status) + '</span></td>' +
          '<td class="mono" style="color:var(--ink-soft);">' + esc(l.request_id || '—') + '</td>' +
          '</tr>';
      }).join('');
    } catch (e) {
      tbody.innerHTML = '<tr><td colspan="6" class="empty-row">加载失败：' + esc(e.message) + '</td></tr>';
    }
  }

  async function loadAll() {
    try {
      await loadOverview();
      if (activeTab === 'users') await loadUsers();
      if (activeTab === 'logs') await loadLogs();
    } catch (e) {
      showToast('刷新失败：' + e.message);
    }
  }

  // Wire buttons, pagination, CSV export & 30s auto-refresh
  document.getElementById('refresh-all-btn').addEventListener('click', loadAll);
  document.getElementById('check-bal-btn').addEventListener('click', loadBalance);
  document.getElementById('user-search-btn').addEventListener('click', function () {
    userOffset = 0;
    loadUsers();
  });
  document.getElementById('user-clear-btn').addEventListener('click', function () {
    document.getElementById('user-search').value = '';
    userOffset = 0;
    loadUsers();
  });
  document.getElementById('user-search').addEventListener('keydown', function (e) {
    if (e.key === 'Enter') {
      userOffset = 0;
      loadUsers();
    }
  });
  document.getElementById('users-prev-btn').addEventListener('click', function () {
    userOffset = Math.max(0, userOffset - USER_PAGE_SIZE);
    loadUsers();
  });
  document.getElementById('users-next-btn').addEventListener('click', function () {
    userOffset += USER_PAGE_SIZE;
    loadUsers();
  });
  document.getElementById('user-export-csv-btn').addEventListener('click', function () {
    if (!latestUsersRows.length) {
      showToast('当前页没有可导出的用户数据');
      return;
    }
    downloadCsv(
      'jian_schedule_users_' + new Date().toISOString().slice(0, 10) + '.csv',
      ['用户ID', '邮箱', '封禁截止', '今日AI用量', '累计AI用量', '活跃同步记录数', '注册时间', '最近登录'],
      latestUsersRows.map(function (u) {
        return [u.id, u.email || '', u.banned_until || '', u.today_ai_used || 0, u.total_ai_used || 0, u.active_records || 0, u.created_at || '', u.last_sign_in_at || ''];
      })
    );
  });

  document.getElementById('log-refresh-btn').addEventListener('click', function () {
    logOffset = 0;
    loadLogs();
  });
  document.getElementById('log-clear-btn').addEventListener('click', function () {
    document.getElementById('log-search').value = '';
    document.getElementById('log-status').value = '';
    document.getElementById('log-kind').value = '';
    logOffset = 0;
    loadLogs();
  });
  document.getElementById('log-search').addEventListener('keydown', function (e) {
    if (e.key === 'Enter') {
      logOffset = 0;
      loadLogs();
    }
  });
  document.getElementById('log-status').addEventListener('change', function () {
    logOffset = 0;
    loadLogs();
  });
  document.getElementById('log-kind').addEventListener('change', function () {
    logOffset = 0;
    loadLogs();
  });
  document.getElementById('logs-prev-btn').addEventListener('click', function () {
    logOffset = Math.max(0, logOffset - LOG_PAGE_SIZE);
    loadLogs();
  });
  document.getElementById('logs-next-btn').addEventListener('click', function () {
    logOffset += LOG_PAGE_SIZE;
    loadLogs();
  });
  document.getElementById('log-export-csv-btn').addEventListener('click', function () {
    if (!latestLogsRows.length) {
      showToast('当前页没有可导出的审计日志');
      return;
    }
    downloadCsv(
      'jian_schedule_ai_logs_' + new Date().toISOString().slice(0, 10) + '.csv',
      ['时间', '用户邮箱', '用户ID', '类型', '模型', '状态', 'RequestID'],
      latestLogsRows.map(function (l) {
        return [l.created_at || '', l.email || '', l.owner_id || '', l.kind || '', l.model || '', l.status || '', l.request_id || ''];
      })
    );
  });

  const autoChk = document.getElementById('auto-refresh-chk');
  autoChk.addEventListener('change', function () {
    if (autoRefreshTimer) {
      clearInterval(autoRefreshTimer);
      autoRefreshTimer = null;
    }
    if (autoChk.checked) {
      autoRefreshTimer = setInterval(function () {
        if (!document.hidden && !appView.classList.contains('hidden')) {
          loadAll();
        }
      }, 30000);
      showToast('已开启每 30 秒自动刷新（切至后台自动暂停）');
    }
  });

  document.getElementById('cleanup-stuck-btn').addEventListener('click', async function () {
    if (!confirm('将所有超过 15 分钟仍处于 reserved 状态的异常记录退还为 refunded？')) return;
    try {
      const res = await api('/ai-logs/cleanup-stuck', { method: 'POST' });
      showToast('已清理退还 ' + (res.refundedCount || 0) + ' 条异常预占记录');
      await Promise.all([loadOverview(), loadLogs()]);
    } catch (e) {
      showToast('清理失败：' + e.message);
    }
  });

  document.getElementById('logout-btn').addEventListener('click', async function () {
    try { await api('/logout', { method: 'POST' }); } catch (_) {}
    showLogin();
    showToast('已安全退出运维台');
  });

  loginForm.addEventListener('submit', async function (e) {
    e.preventDefault();
    loginErr.classList.add('hidden');
    loginBtn.disabled = true;
    loginBtn.textContent = '验证中…';
    try {
      const username = document.getElementById('u-input').value.trim();
      const password = document.getElementById('p-input').value;
      const res = await api('/login', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ username: username, password: password })
      });
      document.getElementById('p-input').value = '';
      showApp(res.username);
    } catch (err) {
      loginErr.textContent = err.message || '登录失败';
      loginErr.classList.remove('hidden');
    } finally {
      loginBtn.disabled = false;
      loginBtn.textContent = '安全登录';
    }
  });

  // Boot: check session
  api('/session')
    .then(function (s) {
      if (s && s.authenticated) showApp(s.username);
      else showLogin();
    })
    .catch(function () { showLogin(); });
})();
