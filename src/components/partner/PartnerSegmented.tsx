import type { Icon } from '@phosphor-icons/react';

export interface PartnerSegmentOption {
  id: string;
  label: string;
  icon?: Icon;
}

interface PartnerSegmentedProps {
  options: PartnerSegmentOption[];
  value: string;
  onChange: (id: string) => void;
  className?: string;
}

export function PartnerSegmented({
  options,
  value,
  onChange,
  className = '',
}: PartnerSegmentedProps): React.JSX.Element {
  return (
    <div
      className={`flex flex-wrap gap-1 rounded-xl border border-[var(--border-subtle)] bg-[var(--bg-secondary)] p-1 ${className}`}
    >
      {options.map(({ id, label, icon: IconCmp }) => {
        const selected = value === id;
        return (
          <button
            key={id}
            type="button"
            onClick={() => onChange(id)}
            className={`flex min-h-11 min-w-[4.5rem] flex-1 items-center justify-center gap-1.5 rounded-lg px-2 py-2.5 text-sm font-semibold transition-colors ${
              selected
                ? 'border border-[var(--role-primary)] bg-[var(--role-primary-subtle)] text-[var(--role-content)]'
                : 'text-[var(--content-secondary)] hover:bg-[var(--bg-tertiary)]'
            }`}
          >
            {IconCmp && <IconCmp size={16} weight={selected ? 'fill' : 'regular'} />}
            {label}
          </button>
        );
      })}
    </div>
  );
}