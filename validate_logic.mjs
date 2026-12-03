// Локальные проверки без Docker: разбор команд и подписей к фото, ответы модели, права,
// зеркало правил PostgreSQL (замки на повтор, вес с допуском, решения менеджера).
// Функции из верхней части подставляются в узлы Code сценария n8n. SQL этим скриптом НЕ выполняется.
// Запуск: node validate_logic.mjs
import { pathToFileURL } from 'node:url';

export function isUser(fromId, allowedId) {
  return Number(allowedId) !== 0 && String(fromId) === String(allowedId);
}

export function parseCommand(text) {
  const t = String(text || '').trim();
  if (/^\/start\b/.test(t)) return { kind: 'start' };
  let m = /^\/return\s+([A-Za-z0-9-]{3,32})(?:\s+([A-Za-zА-Яа-я0-9-]{4,40}))?$/.exec(t);
  if (m) return { kind: 'open', order: m[1].toUpperCase(), serial: m[2] || '' };
  m = /^\/(approve|reject|release)\s+(\d{1,12})$/.exec(t);
  if (m) return { kind: 'decide', action: m[1], returnId: Number(m[2]), note: '' };
  m = /^\/override\s+(\d{1,12})\s+([\s\S]{10,300})$/.exec(t);
  if (m) return { kind: 'decide', action: 'override', returnId: Number(m[1]), note: m[2].replace(/\s+/g, ' ').trim() };
  return { kind: 'help' };
}

// Подпись к фото: «serial 5», «weight 5 585», «seal 5». Принимаются и русские слова.
export function parseCaption(caption) {
  const t = String(caption || '').trim().toLowerCase();
  let m = /^(serial|seal|серийный|пломба)\s+(\d{1,12})$/.exec(t);
  if (m) return { kind: m[1] === 'serial' || m[1] === 'серийный' ? 'serial' : 'seal', returnId: Number(m[2]), grams: '' };
  m = /^(weight|вес)\s+(\d{1,12})\s+(\d{1,6})(?:\s*(?:g|г))?$/.exec(t);
  if (m) return { kind: 'weight', returnId: Number(m[2]), grams: m[3] };
  return null;
}

export function parseCallback(data) {
  const m = /^(approve|reject):(\d{1,12})$/.exec(String(data || ''));
  return m ? { action: m[1], returnId: Number(m[2]) } : null;
}

export function normSerial(value) {
  const cyr = 'АВЕКМНОРСТУХ';
  const lat = 'ABEKMHOPCTYX';
  return [...String(value ?? '').toUpperCase()]
    .map((ch) => (cyr.includes(ch) ? lat[cyr.indexOf(ch)] : ch))
    .join('')
    .replace(/[^A-Z0-9]/g, '');
}

// Модели не показываем ожидаемый номер, чтобы она не «подогнала» ответ. Нечитаемое даёт пустую строку.
export function serialFromModel(response) {
  let o;
  try { o = JSON.parse(response || '{}'); } catch (e) { return ''; }
  if (typeof o?.serial !== 'string') return '';
  const s = normSerial(o.serial);
  return s.length >= 4 && s.length <= 40 ? s : '';
}

// Только явные «intact» и «broken». Всё остальное: не разобрать.
export function sealFromModel(response) {
  let o;
  try { o = JSON.parse(response || '{}'); } catch (e) { return 'unclear'; }
  const v = String(o?.seal ?? '').trim().toLowerCase();
  return v === 'intact' || v === 'broken' ? v : 'unclear';
}

// ---------- зеркало SQL (только для проверки правил) ----------
export function weightOk(shippedG, returnG, toleranceG = 15) {
  return Math.abs(returnG - shippedG) <= toleranceG;
}

export function statusAfterChecks({ serialOk = null, weightOk: w = null, sealOk = null }) {
  if (serialOk === false || w === false || sealOk === false) return 'HOLD';
  return serialOk && w && sealOk ? 'CHECKS_PASSED' : 'CHECKING';
}

export function openMirror(returns, order, serial) {
  const s = normSerial(serial);
  const pair = returns.some((r) => r.serial === s && r.order === order);
  const active = returns.some((r) => r.serial === s && r.status !== 'RELEASED');
  return pair || active ? 'RETURN_LOCKED' : 'CHECKING';
}

export function decideMirror(status, action, note = '') {
  if (action === 'approve' && status === 'CHECKS_PASSED') return 'APPROVED';
  if (action === 'override' && ['CHECKING', 'HOLD'].includes(status) && note.trim().length >= 10) return 'APPROVED';
  if (action === 'reject' && ['CHECKING', 'HOLD', 'CHECKS_PASSED'].includes(status)) return 'REJECTED';
  if (action === 'release' && ['APPROVED', 'REJECTED'].includes(status)) return 'RELEASED';
  return null;
}

// ---------- проверки ----------
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  let ok = 0;
  let all = 0;
  const t = (name, got, want) => {
    all++;
    const pass = JSON.stringify(got) === JSON.stringify(want);
    if (pass) ok++;
    console.log((pass ? 'OK   ' : 'FAIL ') + name + (pass ? '' : ' -> ' + JSON.stringify(got)));
  };
  t('права: свой чат', isUser(5, '5'), true);
  t('права: чужой чат', isUser(6, '5'), false);
  t('права: чат не задан', isUser(0, '0'), false);
  t('команда возврата', parseCommand('/return demo-0001'), { kind: 'open', order: 'DEMO-0001', serial: '' });
  t('возврат с серийным', parseCommand('/return DEMO-0001 SN-0000-A').serial, 'SN-0000-A');
  t('кривая команда', parseCommand('/return x').kind, 'help');
  t('одобрение', parseCommand('/approve 7'), { kind: 'decide', action: 'approve', returnId: 7, note: '' });
  t('override без причины', parseCommand('/override 7 ок').kind, 'help');
  t('override с причиной', parseCommand('/override 7 проверил техник, прибор исправен').action, 'override');
  t('подпись: серийный', parseCaption('serial 7'), { kind: 'serial', returnId: 7, grams: '' });
  t('подпись: вес по-русски', parseCaption('Вес 7 585 г'), { kind: 'weight', returnId: 7, grams: '585' });
  t('подпись: вес без числа', parseCaption('weight 7'), null);
  t('подпись: пломба', parseCaption('пломба 7').kind, 'seal');
  t('кнопка', parseCallback('approve:7'), { action: 'approve', returnId: 7 });
  t('кнопка: мусор', parseCallback('approve:7;drop'), null);
  t('серийный: кириллица и дефисы', normSerial('SN-0000-А'), 'SN0000A');
  t('модель: номер', serialFromModel('{"serial":"sn 0000 a"}'), 'SN0000A');
  t('модель: мусор', serialFromModel('не вижу'), '');
  t('модель: пусто', serialFromModel('{"serial":""}'), '');
  t('пломба: цела', sealFromModel('{"seal":"intact"}'), 'intact');
  t('пломба: выдуманный ответ', sealFromModel('{"seal":"probably fine"}'), 'unclear');
  t('вес: граница 15 г', weightOk(640, 625), true);
  t('вес: 16 г', weightOk(640, 624), false);
  t('вес: 585 против 640', weightOk(640, 585), false);
  t('статус: вес не прошёл при целой пломбе', statusAfterChecks({ serialOk: true, weightOk: false, sealOk: true }), 'HOLD');
  t('статус: не всё проверено', statusAfterChecks({ serialOk: true, weightOk: true }), 'CHECKING');
  t('статус: всё прошло', statusAfterChecks({ serialOk: true, weightOk: true, sealOk: true }), 'CHECKS_PASSED');
  const reg = [{ order: 'DEMO-0001', serial: 'SN0000A', status: 'CHECKING' }];
  t('замок: тот же заказ', openMirror(reg, 'DEMO-0001', 'SN0000A'), 'RETURN_LOCKED');
  t('замок: другая накладная', openMirror(reg, 'DEMO-0002', 'SN-0000-A'), 'RETURN_LOCKED');
  t('замок: после отказа держится', openMirror([{ ...reg[0], status: 'REJECTED' }], 'DEMO-0002', 'SN0000A'), 'RETURN_LOCKED');
  t('замок снят менеджером: новый заказ', openMirror([{ ...reg[0], status: 'RELEASED' }], 'DEMO-0002', 'SN0000A'), 'CHECKING');
  t('замок снят: старая пара всё равно закрыта', openMirror([{ ...reg[0], status: 'RELEASED' }], 'DEMO-0001', 'SN0000A'), 'RETURN_LOCKED');
  t('одобрить при HOLD нельзя', decideMirror('HOLD', 'approve'), null);
  t('одобрить после проверок', decideMirror('CHECKS_PASSED', 'approve'), 'APPROVED');
  t('override при HOLD', decideMirror('HOLD', 'override', 'проверил техник'), 'APPROVED');
  t('снять замок с открытого нельзя', decideMirror('CHECKING', 'release'), null);
  console.log(`Итого: ${ok}/${all}`);
  process.exit(ok === all ? 0 : 1);
}
