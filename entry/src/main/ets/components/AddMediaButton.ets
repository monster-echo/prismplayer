import { AppStore } from '../services/AppStore';

type AddAction = 'cloud' | 'server' | 'local' | 'link' | 'album' | 'file' | 'folder' | 'wifi' | 'manage' | 'vault';

@ComponentV2
export struct AddMediaButton {
  @Param compact: boolean = false;
  @Param overImage: boolean = false;
  @Param onConnect: (cloud: boolean) => void = () => {};
  @Param onTransfer: () => void = () => {};
  @Param onLink: () => void = () => {};
  @Param onManage: () => void = () => {};
  @Param onVault: () => void = () => {};
  @Local store: AppStore = AppStore.getInstance();
  @Local open: boolean = false;
  @Local local: boolean = false;
  private pending: AddAction | null = null;

  private choose(action: AddAction): void {
    if (action === 'local') {
      this.local = true;
      return;
    }
    this.pending = action;
    this.open = false;
  }

  private async afterDismiss(): Promise<void> {
    this.open = false;
    const action = this.pending;
    this.pending = null;
    this.local = false;
    if (!action) return;
    try {
      if (action === 'cloud' || action === 'server') this.onConnect(action === 'cloud');
      else if (action === 'wifi') this.onTransfer();
      else if (action === 'link') this.onLink();
      else if (action === 'manage') this.onManage();
      else if (action === 'vault') {
        if (this.store.vaultUnlocked) this.store.lockVault();
        else this.onVault();
      } else if (action === 'album') await this.store.importFromGallery();
      else if (action === 'file') await this.store.importLocalVideos();
      else if (action === 'folder') await this.store.importLocalFolder();
    } catch (_e) {
      try { this.getUIContext().getPromptAction().showToast({ message: '未能完成操作，请重新选择' }); } catch (_err) {}
    }
  }

  @Builder
  item(icon: Resource, name: string, detail: string, action: AddAction) {
    Row({ space: 14 }) {
      Image(icon).width(32).height(32).objectFit(ImageFit.Contain)
      Column({ space: 3 }) {
        Text(name).fontSize(16).fontWeight(FontWeight.Medium).fontColor($r('app.color.text_primary'))
        Text(detail).fontSize(13).fontColor($r('app.color.text_secondary')).maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      Image($r('app.media.ic_chevron_right')).width(16).height(16).fillColor($r('app.color.text_muted'))
    }.width('100%').constraintSize({ minHeight: 68 }).padding({ top: 11, bottom: 11, left: 14, right: 14 })
      .borderRadius(14).backgroundColor($r('app.color.bg_elevated'))
      .accessibilityGroup(true).accessibilityText(name + '，' + detail).onClick(() => this.choose(action))
  }

  @Builder
  mediaOptions() {
    Scroll() {
      Column({ space: 9 }) {
        Row({ space: 8 }) {
          if (this.local) {
            Button({ type: ButtonType.Circle }) {
              Image($r('app.media.ic_chevron_left')).width(16).height(16).fillColor($r('app.color.text_primary'))
            }.width(42).height(42).backgroundColor($r('app.color.bg_elevated'))
              .accessibilityText('返回添加方式').onClick(() => { this.local = false; })
          }
          Text(this.local ? '本机与传片' : '添加媒体').fontSize(21).fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.text_primary')).layoutWeight(1)
          Button('取消').height(42).backgroundColor(Color.Transparent).fontSize(15)
            .fontColor($r('app.color.text_secondary')).onClick(() => { this.open = false; })
        }.width('100%').margin({ bottom: 5 })
        if (this.local) {
          this.item($r('app.media.ic_file_video'), '从相册选取', '手机拍摄或保存到相册的视频', 'album')
          this.item($r('app.media.ic_file_doc'), '选择文件', '从文件管理导入视频或音乐', 'file')
          if (canIUse('SystemCapability.FileManagement.UserFileService.FolderSelection')) {
            this.item($r('app.media.ic_file_folder'), '关联文件夹', '记住目录并扫描其中的影音文件', 'folder')
          }
          this.item($r('app.media.ic_protocol_webdav'), '从电脑传片', '在同一 Wi-Fi 下通过浏览器传入', 'wifi')
        } else {
          this.item($r('app.media.ic_cloud_alist'), '连接网盘', '123云盘、坚果云、AList / OpenList', 'cloud')
          this.item($r('app.media.ic_protocol_smb'), '连接 NAS 或媒体库', '家庭存储、飞牛、群晖、Emby、Plex', 'server')
          this.item($r('app.media.ic_protocol_local'), '本机与传片', '相册、本机文件、电脑传片', 'local')
          this.item($r('app.media.ic_protocol_iptv'), '播放链接', '粘贴视频地址，直接播放', 'link')
          if (this.compact) {
            Row({ space: 8 }) {
              Button('片源管理').height(44).layoutWeight(1).fontSize(14).backgroundColor(Color.Transparent)
                .fontColor($r('app.color.text_secondary')).onClick(() => this.choose('manage'))
              Button(this.store.vaultUnlocked ? '锁定私密空间' : '私密空间').height(44).layoutWeight(1).fontSize(14)
                .backgroundColor(Color.Transparent).fontColor($r('app.color.text_secondary')).onClick(() => this.choose('vault'))
            }.width('100%')
          }
        }
      }.width('100%').padding({ left: 18, right: 18, top: 8, bottom: 22 })
    }.width('100%').scrollBar(BarState.Off).edgeEffect(EdgeEffect.Spring)
  }

  build() {
    Button({ type: this.compact ? ButtonType.Circle : ButtonType.Normal }) {
      Row({ space: 5 }) {
        SymbolGlyph($r('sys.symbol.plus')).fontSize(this.compact ? 19 : 16)
          .fontColor([this.compact && !this.overImage ? $r('app.color.text_primary') : Color.White])
        if (!this.compact) {
          Text('添加').fontSize(14).fontWeight(FontWeight.Medium).fontColor(Color.White)
        }
      }.justifyContent(FlexAlign.Center)
    }.height(42).width(this.compact ? 42 : 86).borderRadius(this.compact ? 21 : 12)
      .accessibilityText('添加媒体')
      .backgroundColor(this.compact ? (this.overImage ? '#580C1423' : $r('app.color.bg_elevated')) : $r('app.color.accent_blue'))
      .onClick(() => { this.local = false; this.open = true; })
      .bindSheet(this.open, this.mediaOptions(), {
        height: SheetSize.FIT_CONTENT, showClose: false, dragBar: true,
        backgroundColor: $r('app.color.bg_primary'), onDisappear: () => { this.afterDismiss(); }
      })
  }
}
