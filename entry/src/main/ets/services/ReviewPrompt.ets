import { common } from '@kit.AbilityKit';
import { commentManager } from '@kit.AppGalleryKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppStore } from './AppStore';

const LOG_TAG: string = 'PrismReview';
const KEY_COMPLETED: string = 'review.completedCount';
const KEY_LAST_PROMPT: string = 'review.lastPromptAt';
const MIN_SATISFIED_BEFORE_PROMPT: number = 2;
const MIN_WATCH_MS: number = 10 * 60 * 1000;
const MIN_SHORT_COMPLETE_MS: number = 60 * 1000;
const PROMPT_COOLDOWN_MS: number = 90 * 24 * 60 * 60 * 1000;

/**
 * 应用内评分入口。
 *
 * 只在用户无报错且流畅观影（单次实看 ≥10 分钟，或片长 ≥1 分钟且进度 ≥80%/播完）后计数；
 * 累计 2 次后在退出播放页回到应用时弹出一次，之后 90 天内不再打扰。
 */
export class ReviewPrompt {
  /** 判断一次观影是否属于正向流畅体验。 */
  static isSatisfiedSession(
    watchedMs: number,
    positionMs: number,
    durationMs: number,
    completed: boolean,
    hadError: boolean
  ): boolean {
    if (hadError) return false;
    if (watchedMs >= MIN_WATCH_MS) return true;
    if (durationMs >= MIN_SHORT_COMPLETE_MS && watchedMs >= MIN_SHORT_COMPLETE_MS) {
      if (completed) return true;
      if (positionMs / durationMs >= 0.8) return true;
    }
    return false;
  }

  /**
   * 记录正向观影，并在允许弹窗时触发系统评分弹窗。
   * allowShow=false 用于连播切集场景（只记次数，等用户退回页面再温和弹出）。
   */
  static async onPlaybackSessionEnded(
    store: AppStore,
    context: common.UIAbilityContext | null,
    watchedMs: number,
    positionMs: number,
    durationMs: number,
    completed: boolean,
    hadError: boolean,
    allowShow: boolean
  ): Promise<void> {
    try {
      if (!store.privacyAccepted) return;
      if (!ReviewPrompt.isSatisfiedSession(watchedMs, positionMs, durationMs, completed, hadError)) {
        return;
      }
      const count: number = (await store.getNumberPref(KEY_COMPLETED, 0)) + 1;
      await store.setNumberPref(KEY_COMPLETED, count);
      if (!allowShow || !context || count < MIN_SATISFIED_BEFORE_PROMPT) return;

      const lastPromptAt: number = await store.getNumberPref(KEY_LAST_PROMPT, 0);
      if (lastPromptAt > 0 && Date.now() - lastPromptAt < PROMPT_COOLDOWN_MS) return;

      await store.setNumberPref(KEY_LAST_PROMPT, Date.now());
      await commentManager.showCommentDialog(context);
      hilog.info(0x0001, LOG_TAG, 'comment dialog shown after %{public}d satisfied sessions', count);
    } catch (e) {
      hilog.warn(0x0001, LOG_TAG, 'showCommentDialog skipped: %{public}s', JSON.stringify(e));
    }
  }

  /** 兼容旧调用：播完整部时记录并按需弹出。 */
  static async onPlaybackFinished(store: AppStore, context: common.UIAbilityContext): Promise<void> {
    await ReviewPrompt.onPlaybackSessionEnded(
      store,
      context,
      MIN_WATCH_MS,
      MIN_WATCH_MS,
      MIN_WATCH_MS,
      true,
      false,
      true
    );
  }
}
