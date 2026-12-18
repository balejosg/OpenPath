import React from 'react';
import { AlertTriangle } from 'lucide-react';
import { useT } from '../i18n/product-i18n';
import AppRequestsPanel from '../components/app-requests/AppRequestsPanel';
import type { ClassroomAppsClient } from '../components/classrooms/ClassroomAppsCard';
import Tabs from '../components/ui/Tabs';
import { DomainRequestsBulkActions } from '../components/domain-requests/DomainRequestsBulkActions';
import { DomainRequestsDialogs } from '../components/domain-requests/DomainRequestsDialogs';
import { DomainRequestsFilters } from '../components/domain-requests/DomainRequestsFilters';
import { DomainRequestsTable } from '../components/domain-requests/DomainRequestsTable';
import { useDomainRequestsViewModel } from '../hooks/useDomainRequestsViewModel';

interface DomainRequestsProps {
  canDeleteRequests?: boolean;
  appsClient?: ClassroomAppsClient;
}

type DomainRequestsTab = 'domains' | 'apps';

export default function DomainRequests({
  canDeleteRequests = true,
  appsClient,
}: DomainRequestsProps) {
  const t = useT();
  const viewModel = useDomainRequestsViewModel({ canDeleteRequests });
  const [activeTab, setActiveTab] = React.useState<DomainRequestsTab>('domains');

  return (
    <div className="space-y-6">
      <Tabs
        tabs={[
          { id: 'domains', label: t('domainRequests.tabs.domains') },
          { id: 'apps', label: t('domainRequests.tabs.apps') },
        ]}
        activeTab={activeTab}
        onChange={(next) => setActiveTab(next as DomainRequestsTab)}
        ariaLabel={t('domainRequests.tabs.ariaLabel')}
        getTabId={(id) => `domain-requests-tab-${id}`}
        getPanelId={(id) => `domain-requests-panel-${id}`}
      />
      {activeTab === 'apps' ? (
        <div
          id="domain-requests-panel-apps"
          role="tabpanel"
          aria-labelledby="domain-requests-tab-apps"
        >
          <AppRequestsPanel {...(appsClient ? { client: appsClient } : {})} />
        </div>
      ) : (
        <div
          id="domain-requests-panel-domains"
          role="tabpanel"
          aria-labelledby="domain-requests-tab-domains"
          className="space-y-6"
        >
          <p className="text-slate-500 text-sm">{t('domainRequests.pageDescription')}</p>

          <DomainRequestsFilters
            searchInputRef={viewModel.filters.searchInputRef}
            searchTerm={viewModel.filters.searchTerm}
            statusFilter={viewModel.filters.statusFilter}
            sortBy={viewModel.filters.sortBy}
            sourceFilter={viewModel.filters.sourceFilter}
            pageSize={viewModel.filters.pageSize}
            admin={viewModel.admin}
            scopeFilter={viewModel.filters.scopeFilter}
            groupFilter={viewModel.filters.groupFilter}
            groupOptions={viewModel.filters.groupOptions}
            myPendingCount={viewModel.filters.myPendingCount}
            allPendingCount={viewModel.filters.allPendingCount}
            onSearchChange={viewModel.filters.onSearchChange}
            onStatusFilterChange={viewModel.filters.onStatusFilterChange}
            onSortChange={viewModel.filters.onSortChange}
            onSourceFilterChange={viewModel.filters.onSourceFilterChange}
            onPageSizeChange={viewModel.filters.onPageSizeChange}
            onScopeFilterChange={viewModel.filters.onScopeFilterChange}
            onGroupFilterChange={viewModel.filters.onGroupFilterChange}
            onClearSearch={viewModel.filters.onClearSearch}
          />

          {!viewModel.loading && viewModel.pendingCount > 0 && (
            <div className="bg-white border border-slate-200 rounded-lg p-4 shadow-sm">
              <div className="flex flex-wrap items-center gap-3 text-sm">
                <span className="font-medium text-slate-700">
                  Pendientes: {viewModel.pendingCount}
                </span>
              </div>
            </div>
          )}

          <DomainRequestsBulkActions
            selectedCount={viewModel.bulkActions.selectedCount}
            bulkRejectReason={viewModel.bulkActions.rejectReason}
            bulkLoading={viewModel.bulkActions.loading}
            bulkProgress={viewModel.bulkActions.progress}
            bulkFailedIds={viewModel.bulkActions.failedIds}
            bulkFailures={viewModel.bulkActions.failures}
            bulkMessage={viewModel.bulkActions.message}
            onBulkRejectReasonChange={viewModel.bulkActions.onRejectReasonChange}
            onApproveSelected={viewModel.bulkActions.onApproveSelected}
            onRejectSelected={viewModel.bulkActions.onRejectSelected}
            onClearSelection={viewModel.bulkActions.onClearSelection}
            onSelectFailed={viewModel.bulkActions.onSelectFailed}
            onRetryFailed={viewModel.bulkActions.onRetryFailed}
          />

          {viewModel.error && (
            <div className="bg-red-50 border border-red-200 rounded-lg p-4 flex items-center gap-3">
              <AlertTriangle className="text-red-500" size={20} />
              <span className="text-red-700">{viewModel.error}</span>
            </div>
          )}

          {viewModel.loading && (
            <div className="bg-white border border-slate-200 rounded-lg p-8 shadow-sm flex justify-center">
              <div className="animate-spin rounded-full h-8 w-8 border-b-2 border-blue-600"></div>
            </div>
          )}

          {!viewModel.loading && !viewModel.error && (
            <DomainRequestsTable model={viewModel.table} />
          )}

          <DomainRequestsDialogs model={viewModel.dialogs} />
        </div>
      )}
    </div>
  );
}
