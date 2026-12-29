import React, { useState } from 'react';
import { AlertTriangle } from 'lucide-react';
import { useT } from '../i18n/product-i18n';
import { DomainRequestsBulkActions } from '../components/domain-requests/DomainRequestsBulkActions';
import { DomainRequestsDialogs } from '../components/domain-requests/DomainRequestsDialogs';
import { DomainRequestsFilters } from '../components/domain-requests/DomainRequestsFilters';
import { DomainRequestsTable } from '../components/domain-requests/DomainRequestsTable';
import {
  RequestHistoryPanel,
  type RulesGroupTarget,
} from '../components/domain-requests/RequestHistoryPanel';
import { Tabs } from '../components/ui/Tabs';
import { ToastContainer, useToast } from '../components/ui/Toast';
import { useDomainRequestsViewModel } from '../hooks/useDomainRequestsViewModel';

type RequestsTab = 'pending' | 'history';

const getTabId = (id: string) => `domain-requests-tab-${id}`;
const getPanelId = (id: string) => `domain-requests-panel-${id}`;

interface DomainRequestsProps {
  canDeleteRequests?: boolean;
  /** Without it the history does not offer to open a group's rules. */
  onNavigateToRules?: (group: RulesGroupTarget) => void;
  /** Opens the screen on All groups, kept even for admins with groups of their own. */
  initialScope?: 'all';
}

export default function DomainRequests({
  canDeleteRequests = true,
  onNavigateToRules,
  initialScope,
}: DomainRequestsProps) {
  const t = useT();
  const viewModel = useDomainRequestsViewModel({ canDeleteRequests, initialScope });
  const [activeTab, setActiveTab] = useState<RequestsTab>('pending');
  // Here rather than in the history, so an undo survives a change of tab.
  const { toasts, dismissToast, success, error } = useToast();

  const tabPanelProps = (tab: RequestsTab) => ({
    role: 'tabpanel',
    id: getPanelId(tab),
    'aria-labelledby': getTabId(tab),
    hidden: activeTab !== tab,
  });

  return (
    <div className="space-y-6">
      <p className="text-slate-500 text-sm">{t('domainRequests.pageDescription')}</p>

      <Tabs
        tabs={[
          {
            id: 'pending',
            label: t('domainRequests.tabs.pending'),
            count: viewModel.filters.allPendingCount,
          },
          { id: 'history', label: t('domainRequests.tabs.history') },
        ]}
        activeTab={activeTab}
        onChange={(id) => setActiveTab(id === 'history' ? 'history' : 'pending')}
        ariaLabel={t('domainRequests.tabs.aria')}
        getTabId={getTabId}
        getPanelId={getPanelId}
        className="[&_[role=tab]]:min-h-11"
      />

      <div {...tabPanelProps('pending')}>
        {activeTab === 'pending' ? (
          <div className="space-y-6">
            <DomainRequestsFilters
              searchInputRef={viewModel.filters.searchInputRef}
              searchTerm={viewModel.filters.searchTerm}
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
                    {t('domainRequests.pendingSummary', { count: viewModel.pendingCount })}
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
          </div>
        ) : null}
      </div>

      <div {...tabPanelProps('history')}>
        {activeTab === 'history' ? (
          <RequestHistoryPanel
            admin={viewModel.admin}
            currentUserId={viewModel.currentUserId}
            notify={{ success, error }}
            onNavigateToRules={onNavigateToRules}
          />
        ) : null}
      </div>

      <DomainRequestsDialogs model={viewModel.dialogs} />
      <ToastContainer toasts={toasts} onDismiss={dismissToast} />
    </div>
  );
}
