// shared helpers for the customer app and the cashier screen
const sb = window.supabase.createClient(LOYALTY.url, LOYALTY.key, {
  auth: { persistSession: true, autoRefreshToken: true }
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
