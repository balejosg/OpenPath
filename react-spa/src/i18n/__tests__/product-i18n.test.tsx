import React from 'react';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { render, screen } from '@testing-library/react';
import { describe, expect, it } from 'vitest';

import {
  OpenPathI18nProvider,
  productI18nCatalogs,
  resolveProductLocale,
  translateProductText,
  useT,
} from '../product-i18n';

function Probe() {
  const t = useT();
  return <div>{t('sidebar.nav.settings')}</div>;
}

describe('product i18n', () => {
  it('defaults unsupported browser locales to English and accepts language regions', () => {
    expect(resolveProductLocale('fr-FR')).toBe('en');
    expect(resolveProductLocale('es-ES')).toBe('es');
    expect(resolveProductLocale(['de-DE', 'en-US'])).toBe('en');
  });

  it('keeps English and Spanish catalogs in key parity', () => {
    expect(Object.keys(productI18nCatalogs.es).sort()).toEqual(
      Object.keys(productI18nCatalogs.en).sort()
    );
  });

  it('fails loudly when a catalog key is missing', () => {
    expect(() => translateProductText('en', 'missing.key')).toThrow(/Missing OpenPath i18n key/);
  });

  it('provides translated labels from context', () => {
    render(
      <OpenPathI18nProvider locale="es">
        <Probe />
      </OpenPathI18nProvider>
    );

    expect(screen.getByText('Ajustes')).toBeInTheDocument();
  });

  it('covers dashboard and classroom visible copy in the product catalog', () => {
    expect(translateProductText('es', 'dashboard.overview.noNotices')).toBe('Sin avisos');
    expect(
      translateProductText('es', 'dashboard.overview.protection', { checked: 1, online: 2 })
    ).toBe('Protección comprobada en 1 de 2 equipos conectados.');
    expect(
      translateProductText('en', 'dashboard.overview.attention.unprotectedPlural', {
        count: 2,
        reason: 'any program can be opened',
      })
    ).toBe('2 unprotected computers: any program can be opened');
    expect(
      translateProductText('es', 'dashboard.overview.attention.otherReasons', {
        reason: 'se puede abrir cualquier programa',
      })
    ).toBe('se puede abrir cualquier programa, y otros motivos');
    expect(
      translateProductText('en', 'dashboard.overview.list.classWithTeacher', {
        teacher: 'Ana',
        time: '11:25',
      })
    ).toBe('Ana · until 11:25');
    expect(
      translateProductText('es', 'dashboard.overview.list.classWithoutTeacher', {
        time: '11:25',
      })
    ).toBe('Clase hasta las 11:25');
    expect(translateProductText('en', 'machineProtection.unprotected', { reason: 'x' })).toBe(
      'Unprotected: x'
    );
    expect(translateProductText('es', 'dashboard.overview.list.unverified', { count: 2 })).toBe(
      'sin comprobar: 2'
    );
    expect(translateProductText('en', 'classrooms.list.title')).toBe('Classrooms');
    expect(translateProductText('en', 'classrooms.tabs.ariaLabel')).toBe(
      'Classroom detail sections'
    );
    expect(translateProductText('en', 'classrooms.tabs.settings')).toBe('Settings');
    expect(translateProductText('en', 'classrooms.tabs.machines')).toBe('Computers');
    expect(translateProductText('en', 'classrooms.tabs.schedule')).toBe('Schedule');
    expect(translateProductText('es', 'classrooms.tabs.ariaLabel')).toBe('Secciones del aula');
    expect(translateProductText('es', 'classrooms.tabs.settings')).toBe('Ajustes');
    expect(translateProductText('es', 'classrooms.tabs.machines')).toBe('Equipos');
    expect(translateProductText('es', 'classrooms.tabs.schedule')).toBe('Horarios');
    expect(translateProductText('es', 'classrooms.dialog.deleteSchedule.title')).toBe(
      'Eliminar horario'
    );
  });

  it('keeps target dashboard and classroom files free of migrated visible literals', () => {
    const repoRoot = resolve(__dirname, '../..');
    const targetSources = [
      'views/Dashboard.tsx',
      'views/Classrooms.tsx',
      'components/classrooms/ClassroomListPane.tsx',
      'components/classrooms/ClassroomDetailPane.tsx',
      'components/classrooms/NewClassroomModal.tsx',
    ]
      .map((relativePath) => readFileSync(resolve(repoRoot, relativePath), 'utf8'))
      .join('\n');

    for (const migratedLiteral of [
      'System status: secure',
      'New classroom',
      'Search classroom...',
      'No classrooms found',
      'Create a classroom to view its settings and status.',
      'Delete schedule',
    ]) {
      expect(targetSources).not.toContain(migratedLiteral);
    }
  });

  it('exposes collapse/expand sidebar toggle labels in both catalogs', () => {
    expect(translateProductText('en', 'sidebar.toggle.collapse')).toBe('Collapse menu');
    expect(translateProductText('en', 'sidebar.toggle.expand')).toBe('Expand menu');
    expect(translateProductText('es', 'sidebar.toggle.collapse')).toBe('Plegar menú');
    expect(translateProductText('es', 'sidebar.toggle.expand')).toBe('Expandir menú');
  });

  it('keeps remaining audited OpenPath UI files catalog-backed and locale-aware', () => {
    const repoRoot = resolve(__dirname, '../..');
    const auditedSources = [
      'components/teacher/TeacherTodayFocusPanel.tsx',
      'components/teacher/TeacherDashboardCalendar.tsx',
      'components/teacher/TeacherScheduleDetailPanel.tsx',
      'components/domain-requests/DomainRequestsFilters.tsx',
      'components/domain-requests/DomainRequestsTable.tsx',
      'components/domain-requests/DomainRequestsDialogs.tsx',
      'components/classrooms/ClassroomScheduleCard.tsx',
      'components/classrooms/ClassroomMachinesCard.tsx',
      'components/RulesTable.tsx',
      'components/weekly-calendar/useWeeklyCalendarLayout.ts',
      'views/Settings.tsx',
    ]
      .map((relativePath) => readFileSync(resolve(repoRoot, relativePath), 'utf8'))
      .join('\n');

    expect(auditedSources).not.toContain("'es-ES'");
    expect(auditedSources).not.toContain('"es-ES"');

    for (const migratedLiteral of [
      'Loading your schedule...',
      "Today's schedule",
      'Schedule details',
      'Domain or computer...',
      'Limpiar busqueda',
      'Mas nuevas',
      'All caught up',
      'Approve requests',
      'Classroom schedule',
      'Registered computers',
      'No active computers',
      'Gestiona tus preferencias esenciales',
      'Coming soon',
    ]) {
      expect(auditedSources).not.toContain(migratedLiteral);
    }
  });
});
