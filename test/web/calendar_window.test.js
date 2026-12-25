const test = require('node:test');
const assert = require('node:assert/strict');

const {
  wireCalendarNavigation,
  parseCivilDate,
  startOfWeek,
  calendarGroupKey,
  addDays,
} = require('../../app/web/calendar_window.js');

function stubElement() {
  const handlers = {};
  return {
    addEventListener: (event, handler) => {
      handlers[event] = handler;
    },
    dispatch: (event) => {
      handlers[event]?.();
    },
    value: '',
  };
}

test('navigation controls delegate to loadCalendar with offsets and dates', () => {
  const calls = [];
  const previous = stubElement();
  const next = stubElement();
  const dateInput = stubElement();
  dateInput.value = '2024-01-05';

  wireCalendarNavigation({ previous, next, dateInput }, (options) => calls.push(options));

  previous.dispatch('click');
  next.dispatch('click');
  dateInput.dispatch('change');

  assert.deepEqual(calls, [
    { offsetDelta: -1, preserveFilters: true },
    { offsetDelta: 1, preserveFilters: true },
    { startDate: '2024-01-05', preserveFilters: true },
  ]);
});

test('parseCivilDate garde le jour écrit, quel que soit le décalage', () => {
  for (const raw of ['2026-10-22T00:00:00+02:00', '2026-10-22T00:00:00Z', '2026-10-22']) {
    const date = parseCivilDate(raw);
    assert.equal(date.getDate(), 22, raw);
    assert.equal(date.getMonth(), 9, raw);
    assert.equal(date.getDay(), 4, raw);
  }
});

test('parseCivilDate rend null pour une valeur vide ou invalide', () => {
  assert.equal(parseCivilDate(''), null);
  assert.equal(parseCivilDate(null), null);
  assert.equal(parseCivilDate('pas une date'), null);
});

test('calendarGroupKey sépare le dimanche 25/10 du lundi 26/10 en semaine', () => {
  const sunday = parseCivilDate('2026-10-25');
  const monday = parseCivilDate('2026-10-26');
  assert.notEqual(calendarGroupKey(sunday, 'week'), calendarGroupKey(monday, 'week'));
  assert.equal(calendarGroupKey(monday, 'week'), '2026-10-26');
});

test('calendarGroupKey sépare le 31/10 du 01/11 en mois', () => {
  const oct = parseCivilDate('2026-10-31T00:00:00+01:00');
  const nov = parseCivilDate('2026-11-01T00:00:00+01:00');
  assert.notEqual(calendarGroupKey(oct, 'month'), calendarGroupKey(nov, 'month'));
  assert.equal(calendarGroupKey(nov, 'month'), '2026-10');
});

test('startOfWeek rend le lundi, en heure locale', () => {
  const start = startOfWeek(parseCivilDate('2026-10-28'));
  assert.equal(start.getDate(), 26);
  assert.equal(start.getDay(), 1);
});

test('addDays traverse le changement d heure du 25/10/2026 sans décaler la borne', () => {
  const end = addDays(parseCivilDate('2026-10-22'), 6);
  assert.equal(end.getDate(), 28);
  assert.equal(end.getHours(), 0);
});
