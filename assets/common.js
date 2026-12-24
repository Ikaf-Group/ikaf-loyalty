// shared helpers for the customer app and the cashier screen
// each staff screen keeps its own sign-in, so the cashier and reviewer can be open in the same browser
// without one login replacing the other (the customer app keeps the default key so nobody is signed out)
const SB_PAGE = (location.pathname.match(/(cashier|review|admin)(\.html)?\/?$/) || [])[1];
const sb = window.supabase.createClient(LOYALTY.url, LOYALTY.key, {
  auth: Object.assign({ persistSession: true, autoRefreshToken: true }, SB_PAGE ? { storageKey: 'ikaf-loyalty-' + SB_PAGE } : {})
});
const $ = (s, el) => (el || document).querySelector(s);
const $$ = (s, el) => Array.from((el || document).querySelectorAll(s));

function esc(s) {
  return String(s ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
}

// turn a Supabase / network error into one Arabic line
function errText(e) {
  if (!e) return 'حصل خطأ، حاول تاني';
  const m = e.message || String(e);
  if (/Invalid login credentials/i.test(m)) return 'الإيميل أو كلمة السر غلط';
  if (/Email not confirmed/i.test(m)) return 'لازم تأكد إيميلك الأول من الرسالة اللي وصلتك';
  if (/User already registered/i.test(m)) return 'الإيميل ده عنده حساب بالفعل، ادخل من "دخول"';
  if (/Password should be at least/i.test(m)) return 'كلمة السر لازم تكون 6 حروف أو أرقام على الأقل';
  if (/Failed to fetch|NetworkError|network/i.test(m)) return 'مفيش اتصال بالإنترنت، حاول تاني';
  if (/rate limit/i.test(m)) return 'محاولات كتير، استنى دقيقة وحاول تاني';
  if (/[؀-ۿ]/.test(m)) return m;          // our own Arabic messages from the database
  return 'حصل خطأ: ' + m;
}

function showMsg(el, text, kind) {
  if (!el) return;
  if (!text) { el.hidden = true; el.textContent = ''; return; }
  el.className = 'msg ' + (kind || 'err');
  el.textContent = text;
  el.hidden = false;
}

async function busy(btn, fn) {
  const old = btn.innerHTML;
  btn.disabled = true; btn.innerHTML = '<span class="spin"></span>';
  try { return await fn(); } finally { btn.disabled = false; btn.innerHTML = old; }
}

// today's date in Saudi Arabia as YYYY-MM-DD
function riyadhToday(offsetDays) {
  const d = new Date(Date.now() + (offsetDays || 0) * 86400000);
  return new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Riyadh' }).format(d);
}

const nf = new Intl.NumberFormat('en-US', { maximumFractionDigits: 2 });
function num(n) { return nf.format(Number(n || 0)); }

function when(ts) {
  return new Intl.DateTimeFormat('ar-EG', { timeZone: 'Asia/Riyadh', day: 'numeric', month: 'short', hour: 'numeric', minute: '2-digit' })
    .format(new Date(ts));
}

// Arabic-Indic digits typed on some phones -> Latin digits
function toLatin(s) {
  return String(s || '').replace(/[٠-٩]/g, d => '٠١٢٣٤٥٦٧٨٩'.indexOf(d)).replace(/[۰-۹]/g, d => '۰۱۲۳۴۵۶۷۸۹'.indexOf(d));
}

async function copyText(t, btn) {
  try { await navigator.clipboard.writeText(t); if (btn) { const o = btn.textContent; btn.textContent = 'اتنسخ ✓'; setTimeout(() => btn.textContent = o, 1500); } } catch (e) {}
}

// "change my password" for staff screens: checks the current password first, then sets the new one
function setupPasswordChange(btn) {
  if (!btn) return;
  const ov = document.createElement('div');
  ov.className = 'overlay'; ov.hidden = true;
  ov.innerHTML = `<div class="sheet">
      <h2 style="margin-top:0">تغيير كلمة السر</h2>
      <label for="pwCur">كلمة السر الحالية</label><input id="pwCur" type="password" class="ltr" autocomplete="current-password">
      <label for="pwNew">كلمة السر الجديدة</label><input id="pwNew" type="password" class="ltr" autocomplete="new-password">
      <label for="pwNew2">اكتبها تاني</label><input id="pwNew2" type="password" class="ltr" autocomplete="new-password">
      <div class="hint">8 حروف أو أرقام على الأقل. لو نسيتها بعد كده، الأدمن يقدر يعملك واحدة جديدة.</div>
      <button class="btn" id="pwSave">غيّر كلمة السر</button>
      <button class="btn ghost" id="pwCancel">إلغاء</button>
      <div id="pwMsg" hidden></div></div>`;
  document.body.appendChild(ov);
  const close = () => { ov.hidden = true; ['#pwCur', '#pwNew', '#pwNew2'].forEach(s => $(s).value = ''); showMsg($('#pwMsg')); };
  btn.addEventListener('click', () => { ov.hidden = false; });
  $('#pwCancel').addEventListener('click', close);
  $('#pwSave').addEventListener('click', () => busy($('#pwSave'), async () => {
    showMsg($('#pwMsg'));
    const cur = $('#pwCur').value, n1 = $('#pwNew').value, n2 = $('#pwNew2').value;
    if (n1.length < 8) return showMsg($('#pwMsg'), 'كلمة السر الجديدة لازم 8 حروف أو أرقام على الأقل');
    if (n1 !== n2) return showMsg($('#pwMsg'), 'الكلمتين الجداد مش زي بعض');
    const { data: u } = await sb.auth.getUser();
    const { error: e1 } = await sb.auth.signInWithPassword({ email: u.user.email, password: cur });
    if (e1) return showMsg($('#pwMsg'), 'كلمة السر الحالية غلط');
    const { error } = await sb.auth.updateUser({ password: n1 });
    if (error) return showMsg($('#pwMsg'), errText(error));
    showMsg($('#pwMsg'), 'اتغيرت ✓ المرة الجاية ادخل بالجديدة.', 'ok');
    setTimeout(close, 1800);
  }));
}
