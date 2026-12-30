import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useState,
  type RefObject,
  type ReactNode,
} from 'react';

type PartnerChromeContextValue = {
  tabsRef: (el: HTMLElement | null) => void;
};

const PartnerChromeContext = createContext<PartnerChromeContextValue | null>(null);

export function PartnerChromeProvider({
  headerRef,
  children,
}: {
  headerRef: RefObject<HTMLElement | null>;
  children: ReactNode;
}): React.JSX.Element {
  const [tabsEl, setTabsEl] = useState<HTMLElement | null>(null);

  const tabsRef = useCallback((el: HTMLElement | null) => {
    setTabsEl(el);
  }, []);

  useEffect(() => {
    const header = headerRef.current;
    if (!header) return;
    const root = header.closest('.role-partner') as HTMLElement | null;
    if (!root) return;

    const sync = () => {
      root.style.setProperty('--partner-header-h', `${header.offsetHeight}px`);
      root.style.setProperty('--partner-tabs-h', tabsEl ? `${tabsEl.offsetHeight}px` : '0px');
    };

    sync();
    const ro = new ResizeObserver(sync);
    ro.observe(header);
    if (tabsEl) ro.observe(tabsEl);

    return () => ro.disconnect();
  }, [headerRef, tabsEl]);

  return <PartnerChromeContext.Provider value={{ tabsRef }}>{children}</PartnerChromeContext.Provider>;
}

export function usePartnerChrome(): PartnerChromeContextValue {
  const ctx = useContext(PartnerChromeContext);
  if (!ctx) {
    throw new Error('usePartnerChrome must be used within PartnerChromeProvider');
  }
  return ctx;
}