// Remote progress belongs to a single receiver. Keep the local clock independent
// until the receiver actually reports playback.
export class CastProgress {
  private generation: number = 0;
  active: boolean = false;
  confirmed: boolean = false;
  playing: boolean = false;
  position: number = 0;
  duration: number = 0;

  begin(position: number, duration: number): number {
    this.active = true;
    this.confirmed = false;
    this.playing = false;
    this.duration = Math.max(0, duration);
    this.position = this.clamp(position);
    return ++this.generation;
  }

  current(id: number): boolean {
    return this.active && this.generation === id;
  }

  clamp(position: number): number {
    if (!Number.isFinite(position)) return this.position;
    return Math.max(0, Math.round(this.duration > 0 ? Math.min(position, this.duration) : position));
  }

  update(id: number, playing?: boolean, position?: number): boolean {
    if (!this.current(id)) return false;
    if (playing === true) this.confirmed = true;
    if (!this.confirmed) return false;
    if (playing !== undefined) this.playing = playing;
    if (position !== undefined && position >= 0) this.position = this.clamp(position);
    return true;
  }

  end(): void {
    this.active = false;
    this.confirmed = false;
    this.playing = false;
    this.generation++;
  }
}
