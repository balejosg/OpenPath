import React from 'react';
import { ArrowLeft } from 'lucide-react';

import { useT } from '../../i18n/product-i18n';

interface ClassroomDetailBackBarProps {
  classroomName: string;
  onBack: () => void;
  buttonRef?: React.Ref<HTMLButtonElement>;
}

/** Leads from a classroom back to the list where both do not fit side by side. */
const ClassroomDetailBackBar: React.FC<ClassroomDetailBackBarProps> = ({
  classroomName,
  onBack,
  buttonRef,
}) => {
  const t = useT();

  return (
    <div className="mb-4 flex min-w-0 items-center gap-3 xl:hidden">
      <button
        type="button"
        ref={buttonRef}
        onClick={onBack}
        className="inline-flex shrink-0 items-center gap-1 rounded-lg border border-slate-300 bg-white px-3 py-1.5 text-sm font-medium text-slate-700 hover:bg-slate-100 touch:min-h-11"
      >
        <ArrowLeft size={16} aria-hidden="true" />
        {t('classrooms.detail.back')}
      </button>
      <p
        className="min-w-0 truncate text-sm font-semibold text-slate-900 touch:whitespace-normal touch:text-clip touch:[overflow-wrap:anywhere]"
        title={classroomName}
      >
        {classroomName}
      </p>
    </div>
  );
};

export default ClassroomDetailBackBar;
