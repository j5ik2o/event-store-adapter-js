/** @type {import("ts-jest/dist/types").InitialOptionsTsJest} */
module.exports = {
  preset: "ts-jest",
  testEnvironment: "node",
  roots: ["<rootDir>/src"],
  testPathIgnorePatterns: ["/node_modules/", "\\.mbt\\.test\\.ts$"],
  collectCoverageFrom: [
    "src/**/*.ts",
    "!src/**/*.test.ts",
    "!src/**/*.spec.ts",
    "!src/internal/test/**",
    "!dist/**",
  ],
  coverageDirectory: "coverage",
  coverageReporters: ["text", "lcov"],
};
