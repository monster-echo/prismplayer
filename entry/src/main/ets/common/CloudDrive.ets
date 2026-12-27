export class CloudDrive {
  static readonly PAN: string = '123云盘';
  static readonly NUT: string = '坚果云';
  static readonly MOUNT: string = 'AList / OpenList';
  static readonly DAV: string = '其他 WebDAV';

  static endpoint(name: string): string {
    if (name === CloudDrive.PAN) return 'https://webdav.123pan.cn/webdav';
    if (name === CloudDrive.NUT) return 'https://dav.jianguoyun.com/dav';
    return '';
  }

  static address(name: string, raw: string): string {
    const base = raw.trim().replace(/\/+$/, '');
    if (name === CloudDrive.MOUNT && /^https?:\/\/[^/?#]+$/i.test(base)) return base + '/dav';
    return base;
  }

  static hint(name: string): string {
    if (name === CloudDrive.PAN) return '在 123 云盘的 WebDAV 授权管理中添加应用，填写该页面提供的用户名和应用密码。';
    if (name === CloudDrive.NUT) return '在坚果云的「账户信息 → 安全选项」添加应用密码，填写账号邮箱和新生成的密码。';
    if (name === CloudDrive.MOUNT) return '使用已挂载网盘的 AList 或 OpenList 服务器。只填主机地址时自动补上 /dav，请使用该服务的账号。';
    return '填写网盘提供的完整 WebDAV 地址。若服务商提供应用密码，请使用应用密码。';
  }

  static validate(name: string, address: string, username: string, password: string): string {
    const url = CloudDrive.address(name, address);
    const expected = CloudDrive.endpoint(name);
    if (!/^https?:\/\/[^/:\s?#@]+(:\d{1,5})?(\/[^?#]*)?$/i.test(url)) {
      return '请填写完整的 http 或 https 地址，账号和密码请分开填写';
    }
    if (expected && url !== expected) return '地址与所选网盘不一致，自定义地址请选其他 WebDAV';
    if (expected && (!username.trim() || !password)) return '请输入网盘的 WebDAV 用户名和应用密码';
    if (password && !username.trim()) return '请补充用户名';
    return '';
  }

  static multistatus(xml: string): boolean {
    return /<(?:[\w-]+:)?multistatus(?:\s|>)/i.test(xml) &&
      /<(?:[\w-]+:)?response(?:\s|>)/i.test(xml) &&
      /<(?:[\w-]+:)?href(?:\s|>)/i.test(xml) &&
      /<\/(?:[\w-]+:)?multistatus\s*>/i.test(xml);
  }
}
