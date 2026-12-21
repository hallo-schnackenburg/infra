// After the scenarios: every picture of the account of the tests goes, also when a scenario broke off in the middle.
import { request } from '@playwright/test'
import { STATE, removeAll } from './support.js'

export default async function teardown() {
  const context = await request.newContext({ storageState: STATE })
  await removeAll(context)
  await context.dispose()
}
