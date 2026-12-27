/** A switch can generate its own seek-to-zero event. Let that finish before
 * submitting the resume request, and never accept it as the requested position. */
export type SoftSeekAction = 'wait' | 'seek' | 'advance' | 'ready' | 'timeout';

export class SoftSeekGate {
  targetMs: number = 0;
  private issued: boolean = false;
  private landed: boolean = false;
  private retried: boolean = false;
  private rendered: boolean = false;
  private deadline: number = 0;
  private started: number = 0;
  private issuedAt: number = 0;

  begin(targetMs: number, now: number, alreadyRendered: boolean = false): void {
    this.targetMs = Math.max(0, Math.round(targetMs));
    this.started = now;
    this.issuedAt = now;
    this.deadline = now + 9000;
    this.issued = false;
    this.landed = false;
    this.retried = false;
    this.rendered = alreadyRendered;
  }

  frame(): void {
    this.rendered = true;
  }

  seekComplete(): void {
    if (this.issued) this.landed = true;
  }

  next(pos: number, now: number, switching: boolean): SoftSeekAction {
    if (now >= this.deadline) return 'timeout';
    if (this.targetMs > 0 && !this.issued) {
      if (switching && now - this.started < 1000) return 'wait';
      this.issued = true;
      this.issuedAt = now;
      return 'seek';
    }
    if (!this.rendered || pos < 0) return 'wait';
    if (this.targetMs === 0) return 'ready';
    // getCurrentPosition may optimistically return an unconfirmed seek target.
    if (!this.landed && now - this.issuedAt < 1800) return 'wait';
    const remaining = this.targetMs - pos;
    if (remaining <= 220 && remaining >= -1500) return 'ready';
    if ((pos < 500 || remaining > 15000 || remaining < -1500) && !this.retried) {
      this.retried = true;
      this.landed = false;
      this.issuedAt = now;
      return 'seek';
    }
    // Never skip through minutes of footage on streams without seek support.
    return remaining > 0 && remaining <= 15000 ? 'advance' : 'timeout';
  }
}
