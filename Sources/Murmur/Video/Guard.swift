func guardedFramework<T>(_ body: () throws -> T) throws -> T {
    try catchingFrameworkException(body)
}
