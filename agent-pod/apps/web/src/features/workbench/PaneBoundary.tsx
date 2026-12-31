import { Component, type ErrorInfo, type ReactNode } from 'react';
import { PRODUCT_NAME } from '@pod/protocol';

interface Props {
  /** What failed, for the message: "conversation", "Review", "Terminal". */
  what: string;
  children: ReactNode;
}

interface State {
  error: Error | null;
}

/**
 * Keeps a crash inside one pane. The chat must stay usable when a side tool
 * throws, and the other way around.
 */
export class PaneBoundary extends Component<Props, State> {
  override state: State = { error: null };

  static getDerivedStateFromError(error: Error): State {
    return { error };
  }

  override componentDidCatch(error: Error, info: ErrorInfo): void {
    console.error(`${PRODUCT_NAME}: the ${this.props.what} pane crashed`, error, info.componentStack);
  }

  override render(): ReactNode {
    const { error } = this.state;
    if (!error) return this.props.children;
    return (
      <div className="empty-state wb-crash" role="alert">
        <div>The {this.props.what} view ran into a problem</div>
        <div className="wb-crash-detail mono">{error.message || 'Unknown error'}</div>
        <button type="button" className="btn sm sec" onClick={() => this.setState({ error: null })}>
          Try again
        </button>
      </div>
    );
  }
}
