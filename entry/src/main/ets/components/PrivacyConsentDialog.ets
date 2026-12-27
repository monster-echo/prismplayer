
@ComponentV2
export struct PrivacyConsentDialog {
  @Param onAccept: () => void = () => {};
  @Param onDecline: () => void = () => {};
  @Param onOpenDoc: (docType: string) => void = (docType: string) => {};

  build() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.scrim_backdrop'))
        .backdropBlur(10)

      Column({ space: 16 }) {
        Row({ space: 10 }) {
          Image($r('app.media.ic_brand_prism'))
            .width(38)
            .height(38)
            .borderRadius(10)

          Column({ space: 2 }) {
            Text('欢迎使用棱镜播放器 PrismPlayer')
              .fontSize(17)
              .fontWeight(FontWeight.Bold)
              .fontColor($r('app.color.text_primary'))
            Text('纯血鸿蒙 + 鸿蒙电脑跨端影音播放器')
              .fontSize(12)
              .fontColor($r('app.color.text_secondary'))
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')

        Column({ space: 10 }) {
          Text('隐私与权限说明')
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))

          Text('1. 应用不内置片源，不上传你的影音文件。')
            .fontSize(13)
            .lineHeight(20)
            .fontColor($r('app.color.text_secondary'))

          Text('2. 网络影库缺少海报时，会自动向 TMDB、Apple iTunes、维基百科或 TVmaze 查询片名，跳过本机和隐藏内容。')
            .fontSize(13)
            .lineHeight(20)
            .fontColor($r('app.color.text_secondary'))

          Text('3. 片源账号与密码由系统 HUKS 加密，只存在本机。')
            .fontSize(13)
            .lineHeight(20)
            .fontColor($r('app.color.text_secondary'))

          // 审核要求：政策全文可点击查看，同意按钮须独立且默认不勾选
          Text() {
            Span('点击阅读并同意 ')
            Span('《用户协议》')
              .fontColor($r('app.color.accent_blue'))
              .onClick(() => this.onOpenDoc('agreement'))
            Span(' 与 ')
            Span('《隐私政策》')
              .fontColor($r('app.color.accent_blue'))
              .onClick(() => this.onOpenDoc('privacy'))
          }
          .fontSize(13)
          .lineHeight(20)
          .fontColor($r('app.color.text_secondary'))
        }
        .width('100%')
        .padding(14)
        .borderRadius(12)
        .backgroundColor($r('app.color.bg_secondary'))
        .border({ width: 1, color: $r('app.color.border_subtle') })
        .alignItems(HorizontalAlign.Start)

        Row({ space: 12 }) {
          Button('暂不使用')
            .layoutWeight(1)
            .height(42)
            .fontSize(14)
            .fontColor($r('app.color.text_secondary'))
            .backgroundColor($r('app.color.bg_elevated'))
            .borderRadius(10)
            .onClick(() => this.onDecline())

          Button('同意并继续')
            .layoutWeight(1)
            .height(42)
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(Color.White)
            .backgroundColor($r('app.color.accent_blue'))
            .borderRadius(10)
            .onClick(() => this.onAccept())
        }
        .width('100%')
      }
      .width('90%')
      .constraintSize({ maxWidth: 460 })
      .padding(24)
      .borderRadius(18)
      .backgroundColor($r('app.color.bg_elevated'))
      .border({ width: 1, color: $r('app.color.border_subtle') })
    }
    .width('100%')
    .height('100%')
  }
}
