import { useId, type ReactNode, type JSX } from 'react';
import { cn } from '../../lib/utils';

interface EditableTextProps {
  children: ReactNode;
  /** Without it the text is not editable. */
  onStartEdit?: () => void;
  title?: string;
  ariaLabel?: string;
  /** Read after the name, for a hint that the `title` also carries along other text. */
  description?: string;
  /** Marks the button, so that focus can come back to it. */
  editOrigin?: string;
  className?: string;
}

/** Text that turns into a field when clicked, tapped or chosen with the keyboard. */
export function EditableText({
  children,
  onStartEdit,
  title,
  ariaLabel,
  description,
  editOrigin,
  className,
}: EditableTextProps): JSX.Element {
  const descriptionId = useId();

  if (!onStartEdit) {
    return (
      <span className={className} title={title}>
        {children}
      </span>
    );
  }

  return (
    <>
      <button
        type="button"
        onClick={(event) => {
          event.stopPropagation();
          onStartEdit();
        }}
        title={title}
        aria-label={ariaLabel}
        aria-describedby={description ? descriptionId : undefined}
        data-edit-origin={editOrigin}
        className="inline-flex min-w-0 max-w-full cursor-pointer items-center rounded text-left focus-visible:outline-2 focus-visible:outline-blue-500 touch:min-h-6 touch:min-w-6"
      >
        <span className={cn('min-w-0 hover:text-blue-600', className)}>{children}</span>
      </button>
      {description && (
        <span id={descriptionId} hidden>
          {description}
        </span>
      )}
    </>
  );
}
