/*
 * Copyright (c) 2024 TiebaPure
 *
 * 本地表情收藏（P4.17）：纯本地 Preferences 存储，无任何网络接口。
 * 长按帖子正文里的表情包 → 收藏到本地 → 表情面板「本地」tab 展示 / 发送 / 移除。
 */

import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

/** 本地收藏的单条表情 */
export interface LocalMemeItem {
  /** 图床原图 url（发送走图片通道，A2 直接引用） */
  url: string;
  /** 缩略图 url（面板展示） */
  thumb: string;
  width: number;
  height: number;
  /** 收藏时间戳（倒序排序） */
  addedAt: number;
}

const STORE_NAME: string = 'tieba_local_memes';
const KEY_ITEMS: string = 'local_memes';
const MAX_COUNT: number = 100;
const TAG: string = 'LocalMemeStore';

export class LocalMemeStore {
  private static instance: LocalMemeStore | null = null;
  private store: preferences.Preferences | null = null;

  static getInstance(): LocalMemeStore {
    if (LocalMemeStore.instance === null) {
      LocalMemeStore.instance = new LocalMemeStore();
    }
    return LocalMemeStore.instance;
  }

  /** 幂等初始化 */
  async init(context: common.Context): Promise<void> {
    if (this.store !== null) {
      return;
    }
    try {
      this.store = await preferences.getPreferences(context, STORE_NAME);
    } catch (e) {
      hilog.error(0x0000, TAG, 'init error: %{public}s', JSON.stringify(e));
    }
  }

  private requireStore(): preferences.Preferences {
    if (this.store === null) {
      throw new Error('LocalMemeStore 未初始化');
    }
    return this.store;
  }

  /** 读取全部本地收藏（倒序，过滤无效项） */
  async load(): Promise<LocalMemeItem[]> {
    try {
      const raw: string = await this.requireStore().get(KEY_ITEMS, '[]') as string;
      const list: LocalMemeItem[] = JSON.parse(raw) as LocalMemeItem[];
      if (!Array.isArray(list)) {
        return [];
      }
      const safe: LocalMemeItem[] = [];
      for (const item of list) {
        if (item === null || item === undefined || item.url === undefined || item.url.length === 0) {
          continue;
        }
        safe.push({
          url: item.url,
          thumb: item.thumb ?? item.url,
          width: Number(item.width ?? 0),
          height: Number(item.height ?? 0),
          addedAt: Number(item.addedAt ?? 0)
        } as LocalMemeItem);
      }
      return safe;
    } catch (e) {
      hilog.info(0x0000, TAG, 'load fail: %{public}s', (e as Error).message ?? '');
      return [];
    }
  }

  private async save(list: LocalMemeItem[]): Promise<void> {
    const store: preferences.Preferences = this.requireStore();
    await store.put(KEY_ITEMS, JSON.stringify(list.slice(0, MAX_COUNT)));
    await store.flush();
  }

  /** 新增收藏（同 url 去重 → 置顶，超上限裁剪最旧） */
  async add(item: LocalMemeItem): Promise<LocalMemeItem[]> {
    const list: LocalMemeItem[] = await this.load();
    const next: LocalMemeItem[] = list.filter((x: LocalMemeItem): boolean => x.url !== item.url);
    next.unshift(item);
    const trimmed: LocalMemeItem[] = next.slice(0, MAX_COUNT);
    await this.save(trimmed);
    return trimmed;
  }

  /** 移除一条（按 url） */
  async remove(url: string): Promise<LocalMemeItem[]> {
    const list: LocalMemeItem[] = await this.load();
    const next: LocalMemeItem[] = list.filter((x: LocalMemeItem): boolean => x.url !== url);
    await this.save(next);
    return next;
  }

  /** 批量移除（管理页多选移除） */
  async removeBatch(urls: string[]): Promise<LocalMemeItem[]> {
    const list: LocalMemeItem[] = await this.load();
    const set: Set<string> = new Set<string>(urls);
    const next: LocalMemeItem[] = list.filter((x: LocalMemeItem): boolean => !set.has(x.url));
    await this.save(next);
    return next;
  }

  /** 整体重排保存（管理页拖拽排序后调用） */
  async reorder(list: LocalMemeItem[]): Promise<void> {
    await this.save(list);
  }

  /** 是否已收藏（按 url） */
  async has(url: string): Promise<boolean> {
    const list: LocalMemeItem[] = await this.load();
    return list.some((x: LocalMemeItem): boolean => x.url === url);
  }

  /** 批量导入（P4.38 备份导入，合并去重）：现有保留，备份里的新表情追加；按收藏时间倒序，上限裁剪 */
  async importBatch(items: LocalMemeItem[]): Promise<LocalMemeItem[]> {
    const existing: LocalMemeItem[] = await this.load();
    const seen: Set<string> = new Set<string>();
    const merged: LocalMemeItem[] = [];
    for (const item of existing) {
      if (item.url.length > 0 && !seen.has(item.url)) {
        seen.add(item.url);
        merged.push(item);
      }
    }
    for (const item of items) {
      if (item === null || item === undefined || item.url === undefined || item.url.length === 0 || seen.has(item.url)) {
        continue;
      }
      seen.add(item.url);
      merged.push({
        url: item.url,
        thumb: item.thumb ?? item.url,
        width: Number(item.width ?? 0),
        height: Number(item.height ?? 0),
        addedAt: Number(item.addedAt ?? Date.now())
      } as LocalMemeItem);
    }
    merged.sort((a: LocalMemeItem, b: LocalMemeItem): number => b.addedAt - a.addedAt);
    const trimmed: LocalMemeItem[] = merged.slice(0, MAX_COUNT);
    await this.save(trimmed);
    return trimmed;
  }
}
