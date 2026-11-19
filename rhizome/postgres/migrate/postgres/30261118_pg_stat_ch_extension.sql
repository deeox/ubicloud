  /**
    * SQL functions of pg_stat_ch.
    *
    * The library is loaded through shared_preload_libraries. The extension
    * adds pg_stat_ch_stats(), which postgres_exporter reads for the queue
    * and export metrics.
    */
CREATE EXTENSION IF NOT EXISTS pg_stat_ch;
