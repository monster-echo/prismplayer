import { CatalogPage } from '../components/CatalogPage';
import { CatalogLaunchPreset } from '../services/LibraryCatalog';

@Entry
@ComponentV2
struct SeriesLibraryPage {
  @Local preset: CatalogLaunchPreset | undefined = undefined;

  aboutToAppear(): void {
    const raw = this.getUIContext().getRouter().getParams() as CatalogLaunchPreset | undefined;
    if (raw) {
      this.preset = raw;
    }
  }

  onBackPress(): boolean {
    this.getUIContext().getRouter().back();
    return true;
  }

  build() {
    Column() {
      CatalogPage({ kind: 'tv', preset: this.preset })
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.bg_primary'))
  }
}
