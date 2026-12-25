;(function attachCalendarWindow(global) {
  const CIVIL_DATE_RE = /^(\d{4})-(\d{2})-(\d{2})/;

  function truncateDate(input) {
    if (!input) return null;
    const parsed = parseCivilDate(input);
    if (!parsed) return null;
    const value = new Date(parsed);
    value.setHours(0, 0, 0, 0);
    return value;
  }

  // Une date civile « AAAA-MM-JJ » (éventuellement suivie d'une heure et d'un
  // décalage, qui sont ignorés) devient minuit en heure locale : le jour écrit
  // reste le jour affiché, quel que soit le fuseau du navigateur.
  function parseCivilDate(raw) {
    if (raw instanceof Date) {
      return Number.isNaN(raw.getTime()) ? null : raw;
    }
    if (raw == null || raw === '') return null;
    const text = String(raw).trim();
    const match = CIVIL_DATE_RE.exec(text);
    if (match) {
      return new Date(Number(match[1]), Number(match[2]) - 1, Number(match[3]));
    }
    const parsed = new Date(text);
    return Number.isNaN(parsed.getTime()) ? null : parsed;
  }

  function addDays(date, days) {
    const copy = new Date(date);
    copy.setDate(copy.getDate() + days);
    return copy;
  }

  function startOfWeek(date) {
    const copy = new Date(date);
    const weekday = (copy.getDay() + 6) % 7;
    copy.setHours(0, 0, 0, 0);
    copy.setDate(copy.getDate() - weekday);
    return copy;
  }

  function localDayKey(date) {
    const year = date.getFullYear();
    const month = `${date.getMonth() + 1}`.padStart(2, '0');
    const day = `${date.getDate()}`.padStart(2, '0');
    return `${year}-${month}-${day}`;
  }

  // Clé de regroupement en heure locale : jamais un instant UTC, pour qu'une
  // date ne change pas de semaine ou de mois selon le fuseau.
  function calendarGroupKey(date, view) {
    if (view === 'month') {
      return `${date.getFullYear()}-${date.getMonth()}`;
    }
    return localDayKey(startOfWeek(date));
  }

  function createCalendarWindowManager(options = {}) {
    const now = options.now || (() => new Date());
    const windowLengthForView = options.windowLengthForView || ((view) => (view === 'month' ? 30 : 7));

    let customStart = null;
    let offset = 0;

    function currentWindow(view) {
      const days = windowLengthForView(view);
      const start = addDays(truncateDate(customStart) || truncateDate(now()), offset * days);
      return { start, end: addDays(start, days - 1), days, offset };
    }

    return {
      current(view) {
        return currentWindow(view);
      },
      shift(view, delta) {
        offset += delta;
        return currentWindow(view);
      },
      setStart(view, date) {
        customStart = truncateDate(date);
        offset = 0;
        return currentWindow(view);
      },
      reset(view) {
        customStart = null;
        offset = 0;
        return currentWindow(view);
      },
    };
  }

  function wireCalendarNavigation(elements, loadCalendar) {
    if (!elements || typeof loadCalendar !== 'function') {
      return;
    }
    const { previous, next, dateInput } = elements;
    if (previous?.addEventListener) {
      previous.addEventListener('click', () => loadCalendar({ offsetDelta: -1, preserveFilters: true }));
    }
    if (next?.addEventListener) {
      next.addEventListener('click', () => loadCalendar({ offsetDelta: 1, preserveFilters: true }));
    }
    if (dateInput?.addEventListener) {
      dateInput.addEventListener('change', () => {
        if (dateInput.value) {
          loadCalendar({ startDate: dateInput.value, preserveFilters: true });
        }
      });
    }
  }

  if (global && typeof global === 'object') {
    global.parseCivilDate = parseCivilDate;
    global.calendarStartOfWeek = startOfWeek;
    global.calendarGroupKey = calendarGroupKey;
    global.createCalendarWindowManager = createCalendarWindowManager;
    global.wireCalendarNavigation = wireCalendarNavigation;
  }

  if (typeof module !== 'undefined' && module.exports) {
    module.exports = {
      addDays,
      truncateDate,
      parseCivilDate,
      startOfWeek,
      calendarGroupKey,
      createCalendarWindowManager,
      wireCalendarNavigation,
    };
  }
})(typeof window !== 'undefined' ? window : globalThis);
